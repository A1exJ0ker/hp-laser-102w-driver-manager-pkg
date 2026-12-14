import Foundation
import Darwin

// MARK: - Command boundary

/// 一次受控 CUPS 命令的结果。stdout 与 stderr 分开收集，便于保守判定。
struct CUPSCommandResult: Equatable, Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

/// Ownership requires the original installed PPD identity and its current contents.
/// Queue names and matching driver contents alone cannot establish ownership.
struct ManagedQueueRecord: Codable, Sendable {
    let printerUUID: UUID?
    let ppdDevice: UInt64
    let ppdInode: UInt64
    let ppdHash: String
    var deviceURI: String
    var pendingURI: String?
    var cupsPrinterID: Int? = nil
    var cupsPrinterUUID: UUID? = nil
    var restoringMissingPPD: Bool? = nil
    var ppdRepairBackup: Data? = nil

    private static let directory = URL(fileURLWithPath: "/private/var/db/com.Manager.HPLaser102wDriver.queues")

    private static func recordURL(_ name: String) throws -> URL {
        let validName = try PrinterConfiguration.validatedQueueName(name)
        return directory.appendingPathComponent(validName.lowercased() + ".json")
    }

    private static func isTrustedDirectory() -> Bool {
        var info = stat()
        return lstat(directory.path, &info) == 0 && info.st_uid == 0
            && (info.st_mode & S_IFMT) == S_IFDIR && (info.st_mode & 0o077) == 0
    }

    static func load(_ name: String) -> Self? {
        guard isTrustedDirectory(), let url = try? recordURL(name),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    func save(_ name: String) throws {
        try Self.prepareDirectory()
        try JSONEncoder().encode(self).write(to: Self.recordURL(name), options: .atomic)
    }

    private static func prepareDirectory() throws {
        if !isTrustedDirectory() {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        }
        guard isTrustedDirectory() else { throw CUPSQueueConfiguratorError.addressChangeUnavailable }
    }

    static func captureOwnership(_ queue: InstallQueueConfiguration, printerUUID: UUID?) throws -> Self {
        guard let uri = CUPSQueueConfigurator.readbackDeviceURI(
            queue.queueName, runner: CUPSQueueConfigurator.processRunner()
        ), PrinterDeviceURI.matches(uri, queue.deviceURI) else {
            throw CUPSQueueConfiguratorError.creationUnconfirmed
        }
        let url = CUPSQueueConfigurator.installedPPDURL(queueName: queue.queueName)
        guard case .existing(let metadata) = try DriverInstallFileSystem.inspect(path: url.path, requireRootOwnership: true),
              let hash = DriverResourceIntegrity.sha256(of: url) else {
            throw CUPSQueueConfiguratorError.installedPPDMismatch
        }
        let identity = CUPSQueueConfigurator.localQueueIdentity(queue.queueName)
        return Self(printerUUID: printerUUID, ppdDevice: metadata.device, ppdInode: metadata.inode,
                    ppdHash: hash, deviceURI: queue.deviceURI, cupsPrinterID: identity?.id,
                    cupsPrinterUUID: identity?.uuid)
    }

    func persistVerifiedOwnership(for queue: InstallQueueConfiguration) throws {
        let name = queue.queueName
        guard pendingURI == nil, restoringMissingPPD != true, ppdRepairBackup == nil,
              PrinterDeviceURI.matches(deviceURI, queue.deviceURI),
              let uri = CUPSQueueConfigurator.readbackDeviceURI(name, runner: CUPSQueueConfigurator.processRunner()),
              PrinterDeviceURI.matches(deviceURI, uri) else {
            throw CUPSQueueConfiguratorError.creationUnconfirmed
        }

        if let cupsPrinterID, let cupsPrinterUUID {
            guard let identity = CUPSQueueConfigurator.localQueueIdentity(name),
                  identity.id == cupsPrinterID, identity.uuid == cupsPrinterUUID else {
                throw CUPSQueueConfiguratorError.creationUnconfirmed
            }
        }
        guard matchesPPD(name) else { throw CUPSQueueConfiguratorError.installedPPDMismatch }
        try save(name)
    }

    static func ppdRecoveryRecord(_ name: String) -> Self? {
        guard (try? PrinterConfiguration.validatedQueueName(name)) == name,
              let record = load(name), record.pendingURI == nil,
              record.ppdHash == DriverResourceIntegrity.expectedPPDSHA256,
              let id = record.cupsPrinterID, let uuid = record.cupsPrinterUUID,
              let identity = CUPSQueueConfigurator.localQueueIdentity(name),
              identity.id == id, identity.uuid == uuid,
              let uri = CUPSQueueConfigurator.readbackDeviceURI(name, runner: CUPSQueueConfigurator.processRunner()),
              PrinterDeviceURI.matches(record.deviceURI, uri) else { return nil }
        return record
    }

    static func canRestoreMissingPPD(
        _ name: String,
        expectedURI: String,
        printerUUID: UUID?,
        resourceRootProvider: () -> URL? = {
            AppResourceLocator.locateDriverRoot(preferPKG: true)
        }
    ) -> Bool {
        guard let printerUUID,
              let record = ppdRecoveryRecord(name),
              record.printerUUID == printerUUID,
              PrinterDeviceURI.matches(record.deviceURI, expectedURI),
              CUPSQueueConfigurator.cliDerivedPPDPath(
                  resourceRootProvider: resourceRootProvider
              ) != nil else {
            return false
        }
        return true
    }

    func damagedPPD(
        at url: URL, metadata: DriverInstallFileMetadata,
        runner: CUPSCommandRunner = CUPSQueueConfigurator.processRunner()
    ) -> Data? {
        guard metadata.device == ppdDevice, metadata.inode == ppdInode,
              metadata.size <= 1_048_576,
              let contents = try? Data(contentsOf: url), contents.count == metadata.size else { return nil }
        if contents.isEmpty { return contents }
        let validation = try? runner(CUPSQueueConfigurator.cupstestppdPath, ["-q", url.path])
        // Only an unreadable format qualifies. Conformance warnings may reflect customization.
        return validation?.exitCode == 3 ? contents : nil
    }

    static func restoreMissingPPD(
        _ name: String,
        expectedURI: String,
        printerUUID: UUID?,
        resourceRootProvider: () -> URL? = { AppResourceLocator.locateDriverRoot(preferPKG: true) }
    ) throws {
        guard let printerUUID, var record = ppdRecoveryRecord(name),
              record.printerUUID == printerUUID,
              PrinterDeviceURI.matches(record.deviceURI, expectedURI),
              let bundled = CUPSQueueConfigurator.cliDerivedPPDPath(resourceRootProvider: resourceRootProvider) else {
            throw CUPSQueueConfiguratorError.ppdRecoveryUnavailable
        }
        let parameters = try CUPSQueueConfigurator.validate(
            queueName: name, deviceURI: record.deviceURI, ppdPath: bundled, displayName: name
        )
        _ = try DriverInstallAtomicInstaller.verifyExistingTarget(
            expectedSHA256: DriverResourceIntegrity.expectedFilterSHA256, requireRootOwnership: true
        )
        let installed = CUPSQueueConfigurator.installedPPDURL(queueName: name)
        let runner = CUPSQueueConfigurator.processRunner()
        let jobs = try runner(CUPSQueueConfigurator.lpstatPath, ["-h", "/var/run/cupsd", "-o", name])
        guard jobs.exitCode == 0, jobs.stdout.isEmpty else {
            throw CUPSQueueConfiguratorError.ppdRecoveryUnavailable
        }
        let originalState = try DriverInstallFileSystem.inspect(path: installed.path, requireRootOwnership: true)
        let needsWrite: Bool
        switch originalState {
        case .missing:
            needsWrite = true
        case .existing(let metadata):
            if record.restoringMissingPPD == true, DriverResourceIntegrity.sha256(of: installed) == record.ppdHash {
                needsWrite = false
            } else if let damaged = record.damagedPPD(at: installed, metadata: metadata),
                      record.ppdRepairBackup.map({ $0 == damaged }) ?? true {
                record.ppdRepairBackup = damaged
                needsWrite = true
            } else {
                throw CUPSQueueConfiguratorError.ppdRecoveryUnavailable
            }
        }
        if needsWrite {
            record.restoringMissingPPD = true
            try record.save(name)
            guard ppdRecoveryRecord(name) != nil,
                  try DriverInstallFileSystem.inspect(path: installed.path, requireRootOwnership: true) == originalState,
                  originalState == .missing || (try? Data(contentsOf: installed)) == record.ppdRepairBackup else {
                throw CUPSQueueConfiguratorError.ppdRecoveryUnavailable
            }
            _ = try? runner(CUPSQueueConfigurator.lpadminPath, ["-h", "/var/run/cupsd", "-p", name, "-P", parameters.ppdPath])
        }
        try CUPSQueueConfigurator.verifyInstalledPPD(parameters)
        guard ppdRecoveryRecord(name) != nil,
              case .existing(let metadata) = try DriverInstallFileSystem.inspect(path: installed.path, requireRootOwnership: true),
              DriverResourceIntegrity.sha256(of: installed) == record.ppdHash else {
            throw CUPSQueueConfiguratorError.ppdRecoveryUnavailable
        }
        try Self(printerUUID: record.printerUUID, ppdDevice: metadata.device, ppdInode: metadata.inode,
                 ppdHash: record.ppdHash, deviceURI: record.deviceURI,
                 cupsPrinterID: record.cupsPrinterID, cupsPrinterUUID: record.cupsPrinterUUID).save(name)
    }

    func matchesPPD(_ name: String) -> Bool {
        let url = CUPSQueueConfigurator.installedPPDURL(queueName: name)
        guard case .existing(let metadata)? = try? DriverInstallFileSystem.inspect(path: url.path, requireRootOwnership: true) else {
            return false
        }
        return metadata.device == ppdDevice && metadata.inode == ppdInode
            && DriverResourceIntegrity.sha256(of: url) == ppdHash
    }

    static func ownership(_ name: String, uri: String?) -> String {
        guard let uri, let record = load(name), record.matchesPPD(name),
              [record.deviceURI, record.pendingURI].compactMap({ $0 }).contains(where: {
                  PrinterDeviceURI.matches($0, uri)
              }) else { return CUPSQueueOwnership.unmanaged.rawValue }
        return CUPSQueueOwnership.appManaged.rawValue
    }

    static func repairQueueState(
        _ name: String,
        operation: QueueStateRepair,
        runner: CUPSCommandRunner = CUPSQueueConfigurator.processRunner(),
        ownership: (String, String?) -> String = Self.ownership
    ) throws {
        let name = try PrinterConfiguration.validatedQueueName(name)
        let uri = CUPSQueueConfigurator.readbackDeviceURI(name, runner: runner)
        guard ownership(name, uri) == CUPSQueueOwnership.appManaged.rawValue else {
            throw CUPSQueueConfiguratorError.queueStateUnconfirmed
        }

        let command: String
        let statusArguments: [String]
        let parse: (String) -> DetectionTriState
        switch operation {
        case .enable:
            command = CUPSQueueConfigurator.cupsenablePath
            statusArguments = ["-p", name]
            parse = DetectionSnapshotService.parseEnabledState
        case .acceptJobs:
            command = CUPSQueueConfigurator.cupsacceptPath
            statusArguments = ["-a", name]
            parse = DetectionSnapshotService.parseAcceptingState
        }

        let before = try runner(CUPSQueueConfigurator.lpstatPath, statusArguments)
        guard before.exitCode == 0 else {
            throw CUPSQueueConfiguratorError.queueStateUnconfirmed
        }
        switch parse(before.stdout) {
        case .success: return
        case .unknown: throw CUPSQueueConfiguratorError.queueStateUnconfirmed
        case .failure: break
        }

        // Read back even if the command's reply is lost after CUPS applies the change.
        _ = try? runner(command, [name])
        let after = try runner(CUPSQueueConfigurator.lpstatPath, statusArguments)
        guard after.exitCode == 0, parse(after.stdout) == .success,
              let currentURI = CUPSQueueConfigurator.readbackDeviceURI(name, runner: runner),
              let uri, PrinterDeviceURI.matches(uri, currentURI),
              ownership(name, currentURI) == CUPSQueueOwnership.appManaged.rawValue else {
            throw CUPSQueueConfiguratorError.queueStateUnconfirmed
        }
    }

    static func removeManagedQueue(
        _ name: String,
        runner: CUPSCommandRunner = CUPSQueueConfigurator.processRunner(),
        loadRecord: (String) -> Self? = Self.load,
        verifyPPD: (Self, String) -> Bool = { $0.matchesPPD($1) },
        removeRecord: (String) throws -> Void = { name in
            try FileManager.default.removeItem(at: Self.recordURL(name))
        }
    ) throws {
        let name = try PrinterConfiguration.validatedQueueName(name)
        guard let record = loadRecord(name), record.pendingURI == nil else {
            throw CUPSQueueConfiguratorError.addressChangeUnavailable
        }
        switch CUPSQueueConfigurator.queueExists(name, runner: runner) {
        case .missing:
            // Retry after a verified deletion or a lost CLI reply.
            break
        case .exists:
            guard let uri = CUPSQueueConfigurator.readbackDeviceURI(name, runner: runner),
                  PrinterDeviceURI.matches(uri, record.deviceURI), verifyPPD(record, name) else {
                throw CUPSQueueConfiguratorError.rollbackTargetMismatch
            }
            let jobs = try? runner(CUPSQueueConfigurator.lpstatPath, ["-h", "/var/run/cupsd", "-o", name])
            guard let jobs, jobs.exitCode == 0, jobs.stderr.isEmpty else {
                throw CUPSQueueConfiguratorError.queueJobsUnconfirmed
            }
            guard jobs.stdout.isEmpty else {
                throw CUPSQueueConfiguratorError.queueHasActiveJobs
            }
            _ = try? runner(CUPSQueueConfigurator.lpadminPath, ["-x", name])
            guard CUPSQueueConfigurator.queueExists(name, runner: runner) == .missing else {
                throw CUPSQueueConfiguratorError.rollbackFailed
            }
        case .unableToCheck:
            throw CUPSQueueConfiguratorError.queuePresenceUnclear(name)
        }
        try removeRecord(name)
    }

    static func hasOwnershipRecords() -> Bool {
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            return errno != ENOENT
        }
        guard isTrustedDirectory(),
              let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return true
        }
        return files.contains { $0 != installedFilterRecord.lastPathComponent }
    }

    private static var installedFilterRecord: URL {
        directory.appendingPathComponent(".installed-filter.json")
    }

    static func hasInstalledFilterRecord() -> Bool {
        var info = stat()
        return lstat(installedFilterRecord.path, &info) == 0 || errno != ENOENT
    }

    static func rememberInstalledFilter(_ installed: DriverInstallAtomicResult) throws {
        try prepareDirectory()
        try JSONEncoder().encode(installed).write(to: installedFilterRecord, options: .atomic)
    }

    @discardableResult
    static func updateFilterOwnership(
        from original: InstallTargetFileIdentity, to installed: DriverInstallAtomicResult
    ) throws -> Bool {
        guard hasInstalledFilterRecord() else { return true }
        guard isTrustedDirectory() else { throw CUPSQueueConfiguratorError.installedPPDMismatch }
        return try updateFilterOwnershipRecord(at: installedFilterRecord, from: original, to: installed)
    }

    static func updateFilterOwnershipRecord(
        at recordURL: URL, from original: InstallTargetFileIdentity, to installed: DriverInstallAtomicResult
    ) throws -> Bool {
        let data = try Data(contentsOf: recordURL)
        // An interrupted uninstall has its own record format and must retain its quarantine evidence.
        guard let recorded = try? JSONDecoder().decode(DriverInstallAtomicResult.self, from: data) else {
            return false
        }
        if recorded == installed { return true }
        let previous = DriverInstallAtomicResult(
            targetPath: original.targetPath, sha256: original.sha256, size: original.size,
            device: original.device, inode: original.inode
        )
        guard recorded == previous else { return false }
        try JSONEncoder().encode(installed).write(to: recordURL, options: .atomic)
        return true
    }

    private struct InstalledFilterOwnership: Codable {
        let installed: DriverInstallAtomicResult
        let quarantineName: String
    }

    static func removeOwnedFilter(in snapshot: DetectionSnapshot) throws {
        guard isTrustedDirectory() else { return }
        let data: Data
        do {
            data = try Data(contentsOf: installedFilterRecord)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && error.code == NSFileReadNoSuchFileError {
            return
        }
        let ownership: InstalledFilterOwnership
        if let pending = try? JSONDecoder().decode(InstalledFilterOwnership.self, from: data) {
            ownership = pending
        } else {
            ownership = InstalledFilterOwnership(
                installed: try JSONDecoder().decode(DriverInstallAtomicResult.self, from: data),
                quarantineName: ".rastertoqpdl.rollback.\(UUID().uuidString)"
            )
        }
        let installed = ownership.installed
        guard installed.targetPath == DriverResourceIntegrity.expectedFilterInstallPath,
              snapshot.queueEnumeration == .success else {
            throw CUPSQueueConfiguratorError.filterRemovalUnavailable
        }
        let dependents = snapshot.allQueues.filter {
            $0.ppdDetails?.filterPaths.contains(installed.targetPath) == true
        }.map(\.queueName).sorted()
        guard dependents.isEmpty else {
            throw CUPSQueueConfiguratorError.filterStillInUse(dependents)
        }
        guard snapshot.allQueues.allSatisfy({ $0.ppdDetails != nil }) else {
            throw CUPSQueueConfiguratorError.filterRemovalUnavailable
        }
        let state = try DriverInstallFileSystem.inspect(path: installed.targetPath, requireRootOwnership: true)
        try JSONEncoder().encode(ownership).write(to: installedFilterRecord, options: .atomic)
        if state == .missing {
            let quarantine = URL(fileURLWithPath: installed.targetPath).deletingLastPathComponent()
                .appendingPathComponent(ownership.quarantineName)
            try DriverInstallAtomicRollback.cleanupQuarantine(
                installed, quarantinePath: quarantine.path, requireRootOwnership: true, allowAlreadyAbsent: true
            )
        } else {
            try DriverInstallAtomicRollback.removeInstalledFile(
                installed, requireRootOwnership: true, quarantineName: ownership.quarantineName
            )
        }
        try FileManager.default.removeItem(at: installedFilterRecord)
    }

    static func updateAddress(
        _ change: QueueAddressChange,
        confirmedUUID: UUID,
        runner: CUPSCommandRunner = CUPSQueueConfigurator.processRunner(),
        loadRecord: (String) -> Self? = Self.load,
        saveRecord: (Self, String) throws -> Void = { try $0.save($1) },
        verifyPPD: (Self, String) -> Bool = { $0.matchesPPD($1) }
    ) throws {
        let name = try PrinterConfiguration.validatedQueueName(change.queueName)
        let oldURI = try CUPSQueueConfigurator.validateDeviceURI(change.oldURI)
        let newURI = try CUPSQueueConfigurator.validateDeviceURI(change.newURI)
        guard !PrinterDeviceURI.matches(oldURI, newURI),
              URLComponents(string: oldURI)?.scheme?.lowercased() == URLComponents(string: newURI)?.scheme?.lowercased(),
              var record = loadRecord(name), record.printerUUID == confirmedUUID,
              change.printerUUID == confirmedUUID, verifyPPD(record, name),
              let currentURI = CUPSQueueConfigurator.readbackDeviceURI(name, runner: runner) else {
            throw CUPSQueueConfiguratorError.addressChangeUnavailable
        }

        // Reconcile a retry after CUPS accepted the change but the reply or
        // the final ownership write was interrupted.
        if PrinterDeviceURI.matches(currentURI, newURI),
           [record.deviceURI, record.pendingURI].compactMap({ $0 }).contains(where: {
               PrinterDeviceURI.matches($0, newURI)
           }) {
            record.deviceURI = newURI
            record.pendingURI = nil
            try saveRecord(record, name)
            return
        }

        guard PrinterDeviceURI.matches(record.deviceURI, oldURI),
              PrinterDeviceURI.matches(currentURI, oldURI),
              record.pendingURI.map({ PrinterDeviceURI.matches($0, newURI) }) ?? true else {
            throw CUPSQueueConfiguratorError.addressChangeUnavailable
        }
        record.pendingURI = newURI
        try saveRecord(record, name)
        guard verifyPPD(record, name),
              let latestURI = CUPSQueueConfigurator.readbackDeviceURI(name, runner: runner),
              PrinterDeviceURI.matches(latestURI, oldURI) else {
            throw CUPSQueueConfiguratorError.addressChangeUnavailable
        }
        let result = try? runner(CUPSQueueConfigurator.lpadminPath, ["-p", name, "-v", newURI])
        guard let actualURI = CUPSQueueConfigurator.readbackDeviceURI(name, runner: runner),
              verifyPPD(record, name) else {
            throw CUPSQueueConfiguratorError.addressChangeUnavailable
        }
        if PrinterDeviceURI.matches(actualURI, newURI) {
            record.deviceURI = newURI
        } else if result?.exitCode != 0, PrinterDeviceURI.matches(actualURI, oldURI) {
            record.pendingURI = nil
            try saveRecord(record, name)
            throw CUPSQueueConfiguratorError.addressChangeUnavailable
        } else {
            throw CUPSQueueConfiguratorError.addressChangeUnavailable
        }
        record.pendingURI = nil
        try saveRecord(record, name)
    }
}

/// 可注入的命令执行器：第一个参数是 launchPath（绝对路径），第二个参数是
/// 逐项传递的 arguments。禁止把参数拼成命令行字符串交给 shell。
typealias CUPSCommandRunner = (String, [String]) throws -> CUPSCommandResult

enum CUPSQueueConfiguratorError: Error, Equatable, LocalizedError, Sendable {
    case invalidQueueName
    case invalidDeviceURI
    case invalidPPD
    case invalidDisplayName
    case ppdHashMismatch
    case queueAlreadyExists(String)
    case queuePresenceUnclear(String)
    case creationFailed
    case creationUnconfirmed
    case addressChangeUnavailable
    case queueStateUnconfirmed
    case ppdRecoveryUnavailable
    case queueJobsUnconfirmed
    case queueHasActiveJobs
    case managedQueuesRemain
    case filterRemovalUnavailable
    case filterStillInUse([String])
    case installedPPDMismatch
    case rollbackTargetMissing
    case rollbackTargetMismatch
    case rollbackFailed
    case runnerRejectedPath(String)

    var errorDescription: String? {
        switch self {
        case .invalidQueueName:
            return "打印队列名称无效。"
        case .invalidDeviceURI:
            return "打印机设备 URI 无效。"
        case .invalidPPD:
            return "PPD 路径无效或不是受信任的内嵌文件。"
        case .invalidDisplayName:
            return "打印机显示名称无效。"
        case .ppdHashMismatch:
            return "PPD 内容与受信任的 SHA256 不一致。"
        case .queueAlreadyExists(let name):
            return "队列 \(name) 已存在，不会覆盖或重建。"
        case .queuePresenceUnclear(let name):
            return "无法确定队列 \(name) 是否存在，不会创建。"
        case .creationFailed:
            return "队列创建命令执行失败。"
        case .creationUnconfirmed:
            return "无法确认本次队列创建成功。"
        case .addressChangeUnavailable:
            return "无法确认队列归属、设备身份或地址更新结果。请刷新后检查队列状态。"
        case .queueStateUnconfirmed:
            return "无法确认队列归属或修复结果，请刷新后检查队列状态。"
        case .ppdRecoveryUnavailable:
            return "无法确认打印机描述文件的恢复条件或结果，请重新诊断。"
        case .queueJobsUnconfirmed:
            return "无法确认打印队列是否有待处理作业，请刷新队列后重试。"
        case .queueHasActiveJobs:
            return "队列中还有正在打印或等待的作业，请处理完毕后再移除队列。"
        case .managedQueuesRemain:
            return "请先移除本工具管理的打印队列，再卸载过滤器。"
        case .filterRemovalUnavailable:
            return "无法确认过滤器归属或队列依赖，请先重新诊断。"
        case .filterStillInUse(let queues):
            return "以下队列仍使用此过滤器，暂不可卸载：\(queues.joined(separator: "、"))。"
        case .installedPPDMismatch:
            return "无法确认安装后的 PPD、打印默认值或过滤器。"
        case .rollbackTargetMissing:
            return "待回滚队列已不存在，停止回滚以免误删。"
        case .rollbackTargetMismatch:
            return "待回滚队列的设备 URI 与本次创建记录不一致，停止回滚。"
        case .rollbackFailed:
            return "队列回滚命令执行失败。"
        case .runnerRejectedPath(let path):
            return "拒绝执行非受信任的命令路径：\(path)"
        }
    }
}

/// 通过全量校验后的不可变队列参数。
struct ValidatedQueueParameters: Equatable, Sendable {
    let queueName: String
    let deviceURI: String
    let ppdPath: String
    let displayName: String
}

/// 仅在“本次确实创建成功”被证实后产生，用于限定回滚范围。
struct CreatedQueueIdentity: Equatable, Sendable {
    let queueName: String
    let deviceURI: String
}

enum CUPSQueueExistence: Equatable, Sendable {
    case exists
    case missing
    case unableToCheck
}

// MARK: - Configurator

/// 固定 CLI 私有的 CUPS 队列配置组件。
///
/// 设计约束：
/// - 所有外部命令都经 `CUPSCommandRunner` 注入；本轮只使用 mock runner。
/// - 不信任 App/计划提供的 PPD 路径与哈希，始终由固定 CLI 自行推导并校验。
/// - 目标队列已存在或状态不明时一律跳过创建（preserve 语义）。
/// - 回滚只针对已在同一次调用中确认由本次创建的队列身份。
enum CUPSQueueConfigurator {

    static let lpadminPath = "/usr/sbin/lpadmin"
    static let lpstatPath = "/usr/bin/lpstat"
    static let cupsenablePath = "/usr/sbin/cupsenable"
    static let cupsacceptPath = "/usr/sbin/cupsaccept"
    static let cupstestppdPath = "/usr/bin/cupstestppd"
    private static let ipptoolPath = "/usr/bin/ipptool"

    // MARK: Production runner (not invoked in this module's tests)

    /// 生产用 runner：Process + 绝对路径 + 参数数组，不经过任何 shell。
    static func processRunner() -> CUPSCommandRunner {
        { launchPath, arguments in
            guard [lpadminPath, lpstatPath, cupsenablePath, cupsacceptPath, ipptoolPath, cupstestppdPath].contains(launchPath) else {
                throw CUPSQueueConfiguratorError.runnerRejectedPath(launchPath)
            }

            let process = Process()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()

            process.executableURL = URL(fileURLWithPath: launchPath)
            process.arguments = arguments

            var environment = ProcessInfo.processInfo.environment
            environment["LC_ALL"] = "C"
            process.environment = environment
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            do {
                try process.run()
            } catch {
                throw CUPSQueueConfiguratorError.creationFailed
            }

            let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            return CUPSCommandResult(
                exitCode: process.terminationStatus,
                stdout: String(decoding: stdoutData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                stderr: String(decoding: stderrData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    static func localQueueIdentity(
        _ name: String, runner: CUPSCommandRunner = processRunner()
    ) -> (id: Int, uuid: UUID)? {
        guard (try? PrinterConfiguration.validatedQueueName(name)) == name,
              let result = try? runner(ipptoolPath, [
                  "-T", "3", "-tv", "ipp://%2Fvar%2Frun%2Fcupsd/printers/\(name)",
                  "/usr/share/cups/ipptool/get-printer-attributes.test"
              ]), result.exitCode == 0 else { return nil }
        let lines = result.stdout.split(whereSeparator: \.isNewline)
        func attribute(_ label: String) -> String? {
            let values = lines.map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix(label) }
            guard values.count == 1, let value = values.first else { return nil }
            return String(value.dropFirst(label.count))
        }
        guard attribute("printer-name (nameWithoutLanguage) = ") == name,
              let rawID = attribute("printer-id (integer) = "), let id = Int(rawID), id > 0,
              let rawUUID = attribute("printer-uuid (uri) = urn:uuid:"),
              let uuid = UUID(uuidString: rawUUID) else { return nil }
        return (id, uuid)
    }

    // MARK: CLI-derived PPD path

    /// PPD 的权威位置由固定 CLI 从内嵌资源推导，绝不采用计划中的 App 路径。
    static func cliDerivedPPDPath(
        resourceRootProvider: () -> URL? = {
            AppResourceLocator.locateDriverRoot(preferPKG: true)
        }
    ) -> String? {
        guard let root = resourceRootProvider() else {
            return nil
        }

        return root.appendingPathComponent(
            DriverResourceIntegrity.expectedPPDPath
        ).standardizedFileURL.path
    }

    // MARK: Validation

    /// 按校验表逐项验证；`ppdPath` 只是候选值，必须等于固定 CLI 推导出的路径。
    static func validate(
        queueName: String,
        deviceURI: String,
        ppdPath: String,
        displayName: String,
        resourceRootProvider: () -> URL? = {
            AppResourceLocator.locateDriverRoot(preferPKG: true)
        },
        fileValidator: (URL) -> Bool = {
            DriverResourceIntegrity.isRegularFileWithoutSymlink($0)
        },
        hashProvider: (URL) -> String? = DriverResourceIntegrity.sha256(of:)
    ) throws -> ValidatedQueueParameters {
        let validatedName: String
        do {
            validatedName = try PrinterConfiguration.validatedQueueName(queueName)
        } catch {
            throw CUPSQueueConfiguratorError.invalidQueueName
        }

        let normalizedURI = try validateDeviceURI(deviceURI)
        let validatedDisplayName = try validateDisplayName(displayName)
        let trustedPath = try validatePPDPath(
            ppdPath,
            resourceRootProvider: resourceRootProvider,
            fileValidator: fileValidator,
            hashProvider: hashProvider
        )

        return ValidatedQueueParameters(
            queueName: validatedName,
            deviceURI: normalizedURI,
            ppdPath: trustedPath,
            displayName: validatedDisplayName
        )
    }

    /// 供 Executor 从完整队列配置校验：忽略计划中的 ppdSourcePath / ppdSHA256。
    static func validate(
        configuration: InstallQueueConfiguration,
        resourceRootProvider: () -> URL? = {
            AppResourceLocator.locateDriverRoot(preferPKG: true)
        },
        fileValidator: (URL) -> Bool = {
            DriverResourceIntegrity.isRegularFileWithoutSymlink($0)
        },
        hashProvider: (URL) -> String? = DriverResourceIntegrity.sha256(of:)
    ) throws -> ValidatedQueueParameters {
        guard let trustedPath = cliDerivedPPDPath(
            resourceRootProvider: resourceRootProvider
        ) else {
            throw CUPSQueueConfiguratorError.invalidPPD
        }

        return try validate(
            queueName: configuration.queueName,
            deviceURI: configuration.deviceURI,
            ppdPath: trustedPath,
            displayName: configuration.displayName,
            resourceRootProvider: resourceRootProvider,
            fileValidator: fileValidator,
            hashProvider: hashProvider
        )
    }

    static func validateDeviceURI(_ rawValue: String) throws -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            _ = try ManualPrinterEndpoint.fromAdvancedURI(trimmed)
        } catch {
            throw CUPSQueueConfiguratorError.invalidDeviceURI
        }

        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              ["ipp", "ipps"].contains(scheme),
              let host = components.host,
              !host.isEmpty,
              (1...65535).contains(components.port ?? 631),
              !components.path.contains(where: { $0.isWhitespace }) else {
            throw CUPSQueueConfiguratorError.invalidDeviceURI
        }

        return trimmed
    }

    private static func validateDisplayName(_ rawValue: String) throws -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.isEmpty,
              trimmed.count <= PrinterConfiguration.maximumDisplayNameLength,
              !trimmed.unicodeScalars.contains(where: { scalar in
                  scalar.value <= 0x1F || scalar.value == 0x7F
              }) else {
            throw CUPSQueueConfiguratorError.invalidDisplayName
        }

        return trimmed
    }

    private static func validatePPDPath(
        _ candidatePath: String,
        resourceRootProvider: () -> URL?,
        fileValidator: (URL) -> Bool,
        hashProvider: (URL) -> String?
    ) throws -> String {
        guard let trustedPath = cliDerivedPPDPath(
            resourceRootProvider: resourceRootProvider
        ), candidatePath == trustedPath else {
            throw CUPSQueueConfiguratorError.invalidPPD
        }

        let trustedURL = URL(fileURLWithPath: trustedPath)

        guard fileValidator(trustedURL) else {
            throw CUPSQueueConfiguratorError.invalidPPD
        }

        guard hashProvider(trustedURL) == DriverResourceIntegrity.expectedPPDSHA256 else {
            throw CUPSQueueConfiguratorError.ppdHashMismatch
        }

        return trustedPath
    }

    // MARK: Presence queries

    /// 复用预检的保守语义：只有查询成功且有输出才算存在；只有明确的
    /// “目标名称无效”才判不存在；其余情况一律无法判断。
    static func queueExists(
        _ queueName: String,
        runner: CUPSCommandRunner
    ) -> CUPSQueueExistence {
        let result: CUPSCommandResult
        do {
            result = try runner(lpstatPath, ["-p", queueName])
        } catch {
            return .unableToCheck
        }

        if result.exitCode == 0 {
            return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty ? .unableToCheck : .exists
        }

        return isMissingQueueResponse(result, queueName: queueName)
            ? .missing
            : .unableToCheck
    }

    private static func isMissingQueueResponse(
        _ result: CUPSCommandResult,
        queueName: String
    ) -> Bool {
        let output = result.stdout + "\n" + result.stderr

        guard output.contains(queueName) else {
            return false
        }

        let normalized = output.lowercased()
        let knownMissingMarkers = [
            "目的位置名称无效",
            "无效的目的位置名称",
            "unknown destination",
            "invalid destination",
            "unknown printer",
            "printer or class does not exist",
            "printer does not exist",
            "no such printer"
        ]

        return knownMissingMarkers.contains {
            normalized.contains($0.lowercased())
        }
    }

    static func readbackDeviceURI(
        _ queueName: String,
        runner: CUPSCommandRunner
    ) -> String? {
        let result: CUPSCommandResult
        do {
            result = try runner(lpstatPath, ["-v", queueName])
        } catch {
            return nil
        }

        guard result.exitCode == 0 else {
            return nil
        }

        return PrinterDeviceURI.parse(fromLPStat: result.stdout)
    }

    // MARK: Actions

    static func verifyPlannedQueues(
        _ actions: [InstallAction],
        runner: CUPSCommandRunner
    ) throws {
        for action in actions {
            switch action.kind {
            case .createQueue:
                guard let queue = action.queueConfiguration,
                      queueExists(queue.queueName, runner: runner) == .missing else {
                    throw DriverInstallExecutorError.targetStateChanged
                }
            case .preserveExistingQueue:
                guard let queue = action.queueConfiguration,
                      queueExists(queue.queueName, runner: runner) == .exists,
                      let uri = readbackDeviceURI(queue.queueName, runner: runner),
                      PrinterDeviceURI.matches(uri, queue.deviceURI) else {
                    throw DriverInstallExecutorError.targetStateChanged
                }
            default:
                continue
            }
        }
    }

    static func installedPPDURL(queueName: String) -> URL {
        // /etc is a symlink on macOS. Use the fixed physical directory so
        // the file check can still reject symlinks below that directory.
        URL(fileURLWithPath: "/private/etc/cups/ppd")
            .appendingPathComponent(queueName + ".ppd")
    }

    static func verifyInstalledPPD(_ parameters: ValidatedQueueParameters) throws {
        let filterURL = URL(fileURLWithPath: DriverResourceIntegrity.expectedFilterInstallPath)
        guard DriverResourceIntegrity.isRegularFileWithoutSymlink(filterURL),
              FileManager.default.isExecutableFile(atPath: filterURL.path),
              DriverResourceIntegrity.sha256(of: filterURL) == DriverResourceIntegrity.expectedFilterSHA256 else {
            throw CUPSQueueConfiguratorError.installedPPDMismatch
        }
        try verifyInstalledPPDConfiguration(queueName: parameters.queueName, expectedPath: parameters.ppdPath)
    }

    static func verifyInstalledPPDConfiguration(queueName: String, expectedPath: String) throws {
        let installedURL = installedPPDURL(queueName: queueName)
        guard DriverResourceIntegrity.isRegularFileWithoutSymlink(installedURL),
              let expected = try? String(contentsOfFile: expectedPath, encoding: .isoLatin1),
              let actual = try? String(contentsOf: installedURL, encoding: .isoLatin1),
              installedPPDMatches(actual, expected: expected) else {
            throw CUPSQueueConfiguratorError.installedPPDMismatch
        }
    }

    static func installedPPDMatches(_ actual: String, expected: String) -> Bool {
        let keys = ["*ModelName:", "*cupsFilter:", "*DefaultPageSize:",
                    "*DefaultResolution:", "*DefaultColorModel:"]
        func values(_ text: String, key: String) -> [Substring] {
            text.split(whereSeparator: \.isNewline).filter { $0.hasPrefix(key) }
        }
        return keys.allSatisfy { key in
            let expectedValues = values(expected, key: key)
            return expectedValues.count == 1 && values(actual, key: key) == expectedValues
        }
    }

    /// 创建队列并返回“本次确实创建成功”的证据。
    ///
    /// `confirmedIdentity` 在身份被证实后写入；若证实时机之后仍有错误，
    /// 调用方可以据此只回滚本次队列。任何不确定状态都保持 nil。
    static func createQueue(
        _ parameters: ValidatedQueueParameters,
        runner: CUPSCommandRunner,
        confirmedIdentity: inout CreatedQueueIdentity?
    ) throws {
        confirmedIdentity = nil

        switch queueExists(parameters.queueName, runner: runner) {
        case .exists:
            throw CUPSQueueConfiguratorError.queueAlreadyExists(parameters.queueName)
        case .unableToCheck:
            throw CUPSQueueConfiguratorError.queuePresenceUnclear(parameters.queueName)
        case .missing:
            break
        }

        let arguments = [
            "-p", parameters.queueName,
            "-v", parameters.deviceURI,
            "-P", parameters.ppdPath,
            "-D", parameters.displayName,
            "-E"
        ]

        let createResult: CUPSCommandResult
        do {
            createResult = try runner(lpadminPath, arguments)
        } catch {
            throw CUPSQueueConfiguratorError.creationFailed
        }

        guard createResult.exitCode == 0 else {
            throw CUPSQueueConfiguratorError.creationFailed
        }

        guard case .exists = queueExists(parameters.queueName, runner: runner) else {
            throw CUPSQueueConfiguratorError.creationUnconfirmed
        }

        guard let actualURI = readbackDeviceURI(parameters.queueName, runner: runner),
              PrinterDeviceURI.matches(actualURI, parameters.deviceURI) else {
            throw CUPSQueueConfiguratorError.creationUnconfirmed
        }

        confirmedIdentity = CreatedQueueIdentity(
            queueName: parameters.queueName,
            deviceURI: parameters.deviceURI
        )
    }

    static func createQueue(
        _ parameters: ValidatedQueueParameters,
        runner: CUPSCommandRunner
    ) throws -> CreatedQueueIdentity {
        var confirmedIdentity: CreatedQueueIdentity? = nil
        try createQueue(
            parameters,
            runner: runner,
            confirmedIdentity: &confirmedIdentity
        )

        guard let confirmedIdentity else {
            throw CUPSQueueConfiguratorError.creationUnconfirmed
        }

        return confirmedIdentity
    }

    /// 只删除已确认由本次创建的队列；删除前再次核对队列存在与设备 URI。
    static func rollback(
        identity: CreatedQueueIdentity,
        runner: CUPSCommandRunner
    ) throws {
        guard case .exists = queueExists(identity.queueName, runner: runner) else {
            throw CUPSQueueConfiguratorError.rollbackTargetMissing
        }

        guard let actualURI = readbackDeviceURI(identity.queueName, runner: runner),
              PrinterDeviceURI.matches(actualURI, identity.deviceURI) else {
            throw CUPSQueueConfiguratorError.rollbackTargetMismatch
        }

        let result: CUPSCommandResult
        do {
            result = try runner(lpadminPath, ["-x", identity.queueName])
        } catch {
            throw CUPSQueueConfiguratorError.rollbackFailed
        }

        guard result.exitCode == 0 else {
            throw CUPSQueueConfiguratorError.rollbackFailed
        }
    }
}
