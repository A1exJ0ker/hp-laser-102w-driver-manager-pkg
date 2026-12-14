import Foundation
import Darwin
import CryptoKit

struct RecoveryFileEvidence {
    let sha256: String
    let size: Int64
    let device: UInt64
    let inode: UInt64
}

enum DriverInstallRecoveryAuditor {
    private static let directoryFlags =
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    private static let fileFlags =
        O_RDONLY | O_NOFOLLOW | O_CLOEXEC

    static func audit() -> DriverInstallRecoveryReport {
        audit(
            journal: DriverInstallTransactionJournal.shared,
            expectedTarget: DriverResourceIntegrity.expectedFilterInstallPath,
            evidenceProvider: { try evidenceIfPresent($0) }
        )
    }

    // 内部测试入口：使用独立 Journal 和模拟文件证据。
    // 生产入口仍使用系统 Journal、固定目标路径和严格文件系统校验。
    static func audit(
        journal: DriverInstallTransactionJournal,
        expectedTarget: String,
        evidenceProvider: (String) throws -> RecoveryFileEvidence?
    ) -> DriverInstallRecoveryReport {
        do {
            return try auditJournal(
                journal: journal,
                expectedTarget: expectedTarget,
                evidenceProvider: evidenceProvider
            )
        } catch {
            return report(
                .manualIntervention,
                reason: "事务日志或文件证据无法安全验证：\\(String(describing: error))"
            )
        }
    }

    private static func auditJournal(
        journal: DriverInstallTransactionJournal,
        expectedTarget: String,
        evidenceProvider: (String) throws -> RecoveryFileEvidence?
    ) throws -> DriverInstallRecoveryReport {
        guard let record = try journal.loadSnapshot() else {
            return report(
                .noPendingTransaction,
                reason: "未发现事务日志；此结果仅表示当前没有待审查日志，不代表允许真实安装"
            )
        }

        if let queue = record.queueCreation {
            return report(
                .manualIntervention,
                record: record,
                reason: "上次安装涉及队列 \(queue.queueName)，请核对系统队列与记录中的设备 URI。"
            )
        }

        guard record.schemaVersion == 2 ||
              record.schemaVersion == 3 ||
              record.schemaVersion == 4 ||
              record.schemaVersion == 5,
              record.targetPath == expectedTarget,
              let action = record.actionKind,
              let expectedHash = validHash(record.expectedSHA256) else {
            return report(
                .manualIntervention,
                record: record,
                reason: "日志版本、动作类型、目标路径或预期哈希无效"
            )
        }

        let isKeep = action == "keepExistingFilter"
        let isReplace = action == "replaceFilter"
        let isInstall = action == "installFilter"

        guard isKeep || isReplace || isInstall else {
            return report(
                .manualIntervention,
                record: record,
                reason: "无法识别事务动作类型"
            )
        }

        // Schema 4 的新增身份字段必须完整且与事务动作一致。
        // Schema 2/3 保留原有审计规则。
        if (record.schemaVersion == 4 || record.schemaVersion == 5) {
            let originalFieldsValid: Bool

            if isInstall {
                originalFieldsValid =
                    record.originalTargetExists == false &&
                    record.originalTargetDevice == nil &&
                    record.originalTargetInode == nil &&
                    record.originalTargetSize == nil
            } else if isReplace {
                if record.originalTargetExists == true,
                   record.originalTargetDevice != nil,
                   let inode = record.originalTargetInode,
                   let size = record.originalTargetSize {
                    originalFieldsValid = inode > 0 && size >= 0
                } else {
                    originalFieldsValid = false
                }
            } else {
                originalFieldsValid =
                    record.originalTargetExists == nil &&
                    record.originalTargetDevice == nil &&
                    record.originalTargetInode == nil &&
                    record.originalTargetSize == nil
            }

            let pendingFields = [
                record.pendingInstallSHA256 != nil,
                record.pendingInstallSize != nil,
                record.pendingInstallDevice != nil,
                record.pendingInstallInode != nil
            ]

            let pendingFieldsValid: Bool
            if pendingFields.allSatisfy({ !$0 }) {
                pendingFieldsValid = true
            } else if pendingFields.allSatisfy({ $0 }),
                      validHash(record.pendingInstallSHA256) != nil,
                      let size = record.pendingInstallSize,
                      let inode = record.pendingInstallInode {
                pendingFieldsValid = size >= 0 && inode > 0
            } else {
                pendingFieldsValid = false
            }

            let installedMatchesPending: Bool
            if record.installedSHA256 == nil &&
               record.installedSize == nil &&
               record.installedDevice == nil &&
               record.installedInode == nil {
                installedMatchesPending = true
            } else {
                installedMatchesPending =
                    record.installedSHA256?.lowercased() ==
                        record.pendingInstallSHA256?.lowercased() &&
                    record.installedSize == record.pendingInstallSize &&
                    record.installedDevice == record.pendingInstallDevice &&
                    record.installedInode == record.pendingInstallInode
            }

            guard originalFieldsValid,
                  pendingFieldsValid,
                  installedMatchesPending else {
                return report(
                    .manualIntervention,
                    record: record,
                    reason: "Schema 4 的原目标身份或待提交安装身份字段缺失、不完整或相互矛盾"
                )
            }
        }

        let target = try evidenceProvider(expectedTarget)

        // 所有日志中的临时路径都必须是固定目标目录下符合命名规则的文件。
        let targetLeaf = URL(fileURLWithPath: expectedTarget).lastPathComponent
        let parent = URL(fileURLWithPath: expectedTarget).deletingLastPathComponent().path

        func checkedArtifact(_ path: String?, kind: String) throws -> RecoveryFileEvidence? {
            guard let path else { return nil }
            guard validSiblingPath(
                path,
                parent: parent,
                prefix: ".\(targetLeaf).\(kind)."
            ) else {
                throw AuditError.invalidArtifactPath
            }
            return try evidenceProvider(path)
        }

        let backup = try checkedArtifact(record.backupPath, kind: "backup")
        let installTemp = try checkedArtifact(record.installTemporaryPath, kind: "install")
        let quarantine = try checkedArtifact(record.rollbackQuarantinePath, kind: "rollback")
        let restoreTemp = try checkedArtifact(record.restoreTemporaryPath, kind: "restore")

        // 终态必须同时验证目标身份、备份完整性和临时文件清理情况。
        // Schema 5：恢复执行器尚未完成前，任何已持久化的恢复意图
        // 都必须人工介入，不能沿用普通安装事务的安全状态判断。
        if record.schemaVersion == 5 &&
           (
               record.recoveryOperation != nil ||
               record.recoveryStage != nil ||
               record.recoveryTemporarySHA256 != nil ||
               record.recoveryTemporarySize != nil ||
               record.recoveryTemporaryDevice != nil ||
               record.recoveryTemporaryInode != nil
           ) {
            return report(
                .manualIntervention,
                record: record,
                reason: "检测到 Schema 5 恢复意图或恢复临时文件身份；当前版本尚未实现跨重启安全恢复执行器"
            )
        }

        if let terminalReport = auditTerminalRecord(
            record: record,
            target: target,
            backup: backup,
            installTemporary: installTemp,
            quarantine: quarantine,
            restoreTemporary: restoreTemp
        ) {
            return terminalReport
        }

        // Schema 4：验证原目标是否仍为事务开始时登记的文件。
        // 仅在原目标理论上仍应存在的阶段使用此校验。
        func originalTargetIdentityMatches(_ evidence: RecoveryFileEvidence?) -> Bool {
            guard (record.schemaVersion == 4 || record.schemaVersion == 5),
                  record.originalTargetExists == true,
                  let evidence,
                  let device = record.originalTargetDevice,
                  let inode = record.originalTargetInode,
                  let size = record.originalTargetSize else {
                return false
            }

            return evidence.device == device &&
                   evidence.inode == inode &&
                   evidence.size == size &&
                   evidence.sha256 == record.existingSHA256?.lowercased()
        }

        // keep-existing 不应产生文件变更。
        if isKeep {
            if let target,
               target.sha256 == expectedHash,
               installTemp == nil,
               backup == nil,
               quarantine == nil,
               restoreTemp == nil {
                return report(
                    .safeRollback,
                    record: record,
                    reason: "目标文件仍为预期版本，未发现事务临时文件；无需修改目标即可结束该事务"
                )
            }
            return report(
                .manualIntervention,
                record: record,
                reason: "保留现有文件事务出现目标哈希不符或残留文件"
            )
        }

        // failed 不记录失败前阶段，不能与 installed / recoveryRequired 共用判定。
        if record.phase == .failed {
            return auditFailedRecord(
                record: record,
                target: target,
                backup: backup,
                installTemporary: installTemp,
                quarantine: quarantine,
                restoreTemporary: restoreTemp
            )
        }

        // prepared：安装尚未开始，只有原始目标状态完整且无临时文件时才可安全放弃。
        if record.phase == .prepared {
            let originalStateMatches: Bool
            if isInstall {
                originalStateMatches =
                    target == nil &&
                    ((record.schemaVersion != 4 && record.schemaVersion != 5) ||
                     record.originalTargetExists == false)
            } else if let oldHash = validHash(record.existingSHA256),
                      let target {
                originalStateMatches =
                    target.sha256 == oldHash &&
                    ((record.schemaVersion != 4 && record.schemaVersion != 5) ||
                     originalTargetIdentityMatches(target))
            } else {
                originalStateMatches = false
            }

            if originalStateMatches,
               installTemp == nil,
               quarantine == nil,
               restoreTemp == nil,
               backup == nil {
                return report(
                    .safeRollback,
                    record: record,
                    reason: "仍处于 prepared 阶段，原始目标状态未改变且未发现临时文件；无需文件操作即可安全放弃事务"
                )
            }
        }

        // backupReady：必须证明原目标未变、备份内容完整。
        if record.phase == .backupReady,
           isReplace,
           let oldHash = validHash(record.existingSHA256),
           let target,
           target.sha256 == oldHash,
           ((record.schemaVersion != 4 && record.schemaVersion != 5) ||
            originalTargetIdentityMatches(target)),
           let backup,
           backup.sha256 == oldHash,
           backup.size == record.backupSize,
           installTemp == nil,
           quarantine == nil,
           restoreTemp == nil {
            return report(
                .safeRollback,
                record: record,
                reason: "原目标与已登记备份的哈希一致，安装尚未开始；无需恢复文件即可安全放弃事务"
            )
        }

        // installed：只有目标 inode、哈希、大小均与已持久化安装结果一致才可判定。
        if record.phase == .installed ||
           record.phase == .recoveryRequired ||
           record.phase == .failed {
            let installedMatches: Bool

            if let target,
               let installedHash = validHash(record.installedSHA256),
               let device = record.installedDevice,
               let inode = record.installedInode,
               let size = record.installedSize {
                installedMatches =
                    target.sha256 == installedHash &&
                    target.sha256 == expectedHash &&
                    target.device == device &&
                    target.inode == inode &&
                    target.size == size
            } else {
                installedMatches = false
            }

            let backupMatches: Bool
            if isInstall {
                backupMatches = record.backupPath == nil
            } else if let backup,
                      let oldHash = validHash(record.backupSHA256),
                      let oldSize = record.backupSize {
                backupMatches =
                    backup.sha256 == oldHash &&
                    backup.sha256 == record.existingSHA256?.lowercased() &&
                    backup.size == oldSize
            } else {
                backupMatches = false
            }

            if installedMatches,
               backupMatches,
               installTemp == nil,
               quarantine == nil,
               restoreTemp == nil {
                return report(
                    .safeRollback,
                    record: record,
                    reason: "已安装目标的 SHA256、大小、设备号和 inode 均与日志一致，且回滚所需原始备份已验证；当前仅判定可安全回滚，不执行回滚"
                )
            }
        }

        // Schema 4：识别 installing 阶段的原子提交位置。
        // 本段只读取证据，不执行删除、交换或 Journal 状态推进。
        if (record.schemaVersion == 4 || record.schemaVersion == 5),
           record.phase == .installing,
           let pendingHash = validHash(record.pendingInstallSHA256),
           let pendingSize = record.pendingInstallSize,
           let pendingDevice = record.pendingInstallDevice,
           let pendingInode = record.pendingInstallInode,
           pendingSize >= 0,
           pendingInode > 0,
           quarantine == nil,
           restoreTemp == nil {

            func matchesPending(_ evidence: RecoveryFileEvidence?) -> Bool {
                guard let evidence else { return false }
                return evidence.sha256 == pendingHash &&
                       evidence.size == pendingSize &&
                       evidence.device == pendingDevice &&
                       evidence.inode == pendingInode
            }

            let backupMatches: Bool
            if isReplace,
               let backup,
               let backupHash = validHash(record.backupSHA256),
               let oldHash = validHash(record.existingSHA256),
               let backupSize = record.backupSize {
                backupMatches =
                    backup.sha256 == backupHash &&
                    backup.sha256 == oldHash &&
                    backup.size == backupSize
            } else {
                backupMatches = false
            }

            let classification: String?

            if isInstall,
               record.originalTargetExists == false,
               record.backupPath == nil,
               backup == nil {
                if target == nil, matchesPending(installTemp) {
                    classification =
                        "识别为尚未提交：目标仍不存在，安装临时文件与待提交 inode、哈希和大小一致"
                } else if matchesPending(target), installTemp == nil {
                    classification =
                        "识别为已经提交：目标文件与待提交 inode、哈希和大小一致，安装临时文件已不存在"
                } else {
                    classification = nil
                }
            } else if isReplace,
                      record.originalTargetExists == true,
                      backupMatches,
                      validHash(record.existingSHA256) != nil {
                if originalTargetIdentityMatches(target),
                   matchesPending(installTemp) {
                    classification =
                        "识别为尚未交换：目标仍是原始 inode，安装临时文件是待提交的新 inode，备份有效"
                } else if matchesPending(target),
                          originalTargetIdentityMatches(installTemp) {
                    classification =
                        "识别为已经交换：目标是新 inode，安装临时路径仍保存原始 inode，备份有效"
                } else if matchesPending(target),
                          installTemp == nil {
                    classification =
                        "识别为已经提交且旧临时文件已清理：目标是新 inode，安装临时路径不存在，备份有效"
                } else {
                    classification = nil
                }
            } else {
                classification = nil
            }

            if let classification {
                return report(
                    .manualIntervention,
                    record: record,
                    reason: classification + "；当前版本尚未实现该状态的跨重启安全恢复，未执行任何文件操作"
                )
            }
        }

        // rollbackStarted 的原子交换可能处于多个合法中间状态；
        // 当前版本不推断、不尝试自动恢复，统一交由人工处理。
        if record.phase == .rollbackStarted ||
           record.phase == .backupCreating ||
           record.phase == .installing ||
           quarantine != nil ||
           restoreTemp != nil ||
           installTemp != nil {
            return report(
                .manualIntervention,
                record: record,
                reason: "事务处于文件变更中间阶段或存在临时/隔离文件；只读证据不足以唯一确定恢复动作"
            )
        }

        return report(
            .manualIntervention,
            record: record,
            reason: "当前阶段缺少足够的文件身份或哈希证据，不能安全判定回滚条件"
        )
    }

    // .failed 不包含失败前阶段，只允许证据充分的 install 未提交情形安全结束。
    // replace 可能在原目标身份登记前失败，不能仅凭哈希推断原目标 inode 未变。
    static func auditFailedRecord(
        record: DriverInstallJournalSnapshot,
        target: RecoveryFileEvidence?,
        backup: RecoveryFileEvidence?,
        installTemporary: RecoveryFileEvidence?,
        quarantine: RecoveryFileEvidence?,
        restoreTemporary: RecoveryFileEvidence?
    ) -> DriverInstallRecoveryReport {
        guard record.phase == .failed else {
            return report(
                .manualIntervention,
                record: record,
                reason: "该判定入口只接受 failed 事务"
            )
        }

        let installedIdentityAbsent =
            record.installedSHA256 == nil &&
            record.installedSize == nil &&
            record.installedDevice == nil &&
            record.installedInode == nil

        let pendingIdentityAbsent =
            record.pendingInstallSHA256 == nil &&
            record.pendingInstallSize == nil &&
            record.pendingInstallDevice == nil &&
            record.pendingInstallInode == nil

        guard installedIdentityAbsent,
              pendingIdentityAbsent,
              backup == nil,
              installTemporary == nil,
              quarantine == nil,
              restoreTemporary == nil else {
            return report(
                .manualIntervention,
                record: record,
                reason: "failed 事务存在已安装/待提交身份或残留文件，无法证明文件变更未发生"
            )
        }

        let isInstall = record.actionKind == "installFilter"

        guard isInstall,
              (record.schemaVersion == 4 || record.schemaVersion == 5),
              record.originalTargetExists == false,
              record.originalTargetDevice == nil,
              record.originalTargetInode == nil,
              record.originalTargetSize == nil,
              target == nil,
              record.backupPath == nil,
              record.backupSHA256 == nil,
              record.backupSize == nil else {
            return report(
                .manualIntervention,
                record: record,
                reason: "failed 事务缺少可证明未提交的原目标状态，或属于不能安全推断的动作类型"
            )
        }

        return report(
            .safeRollback,
            record: record,
            reason: "failed install 事务明确记录原目标不存在，当前目标仍不存在，且没有待提交/已安装身份或残留文件；可不执行文件操作而安全结束"
        )
    }

    // 纯判定逻辑：不访问文件系统，允许单元测试直接构造证据。
    static func auditTerminalRecord(
        record: DriverInstallJournalSnapshot,
        target: RecoveryFileEvidence?,
        backup: RecoveryFileEvidence?,
        installTemporary: RecoveryFileEvidence?,
        quarantine: RecoveryFileEvidence?,
        restoreTemporary: RecoveryFileEvidence?
    ) -> DriverInstallRecoveryReport? {
        guard record.phase == .completed || record.phase == .rolledBack else {
            return nil
        }

        let action = record.actionKind ?? ""
        let isKeep = action == "keepExistingFilter"
        let isReplace = action == "replaceFilter"
        let isInstall = action == "installFilter"

        guard isKeep || isReplace || isInstall else {
            return report(
                .manualIntervention,
                record: record,
                reason: "事务动作不是受支持的精确类型"
            )
        }

        let noTransientArtifacts =
            installTemporary == nil &&
            quarantine == nil &&
            restoreTemporary == nil

        guard noTransientArtifacts else {
            return report(
                .manualIntervention,
                record: record,
                reason: "事务已经进入终态，但仍存在安装临时文件、回滚隔离文件或恢复临时文件"
            )
        }

        func backupIsValid() -> Bool {
            guard isReplace,
                  let backup,
                  let hash = validHash(record.backupSHA256),
                  let oldHash = validHash(record.existingSHA256),
                  let size = record.backupSize else {
                return false
            }

            return backup.sha256 == hash &&
                   backup.sha256 == oldHash &&
                   backup.size == size
        }

        func backupIsAbsent() -> Bool {
            record.backupPath == nil && backup == nil
        }

        if record.phase == .completed {
            guard let target,
                  let expectedHash = validHash(record.expectedSHA256),
                  target.sha256 == expectedHash else {
                return report(
                    .manualIntervention,
                    record: record,
                    reason: "日志标记 completed，但目标文件不存在或哈希不符"
                )
            }

            let targetIdentityMatches: Bool
            if isKeep {
                targetIdentityMatches = true
            } else if isInstall || isReplace,
                      let hash = validHash(record.installedSHA256),
                      let size = record.installedSize,
                      let device = record.installedDevice,
                      let inode = record.installedInode {
                targetIdentityMatches =
                    target.sha256 == hash &&
                    target.size == size &&
                    target.device == device &&
                    target.inode == inode
            } else {
                targetIdentityMatches = false
            }

            guard targetIdentityMatches else {
                return report(
                    .manualIntervention,
                    record: record,
                    reason: "completed 目标文件与日志记录的安装哈希、大小、设备号或 inode 不一致"
                )
            }

            let backupMatches = isReplace ? backupIsValid() : backupIsAbsent()

            guard backupMatches else {
                return report(
                    .manualIntervention,
                    record: record,
                    reason: "completed 事务的备份缺失、身份不符或内容校验失败"
                )
            }

            return report(
                .confirmedCompleted,
                record: record,
                reason: "目标文件身份与预期内容已验证，备份状态正确，所有事务临时文件均已清理"
            )
        }

        if record.phase == .rolledBack {
            let originalTargetRestored: Bool

            if isInstall {
                originalTargetRestored = target == nil
            } else if isReplace,
                      let oldHash = validHash(record.existingSHA256),
                      let target {
                originalTargetRestored = target.sha256 == oldHash
            } else if isKeep,
                      let expectedHash = validHash(record.expectedSHA256),
                      let target {
                originalTargetRestored = target.sha256 == expectedHash
            } else {
                originalTargetRestored = false
            }

            let backupMatches = isReplace ? backupIsValid() : backupIsAbsent()

            guard originalTargetRestored, backupMatches else {
                return report(
                    .manualIntervention,
                    record: record,
                    reason: "rolledBack 事务的原始目标状态或保留备份无法验证"
                )
            }

            return report(
                .confirmedCompleted,
                record: record,
                reason: "原始目标状态已恢复，备份状态正确，所有事务临时文件均已清理"
            )
        }

        return nil
    }

    private enum AuditError: Error {
        case invalidArtifactPath
        case unsafeDirectory
        case invalidFile
        case fileChanged
        case readFailed
    }

    private static func validHash(_ value: String?) -> String? {
        guard let value,
              value.count == 64,
              value.allSatisfy({ $0.isHexDigit }) else {
            return nil
        }
        return value.lowercased()
    }

    private static func validSiblingPath(
        _ path: String,
        parent: String,
        prefix: String
    ) -> Bool {
        guard URL(fileURLWithPath: path).deletingLastPathComponent().path == parent else {
            return false
        }

        let leaf = URL(fileURLWithPath: path).lastPathComponent
        guard leaf.hasPrefix(prefix) else { return false }

        let uuidText = String(leaf.dropFirst(prefix.count))
        return UUID(uuidString: uuidText)?.uuidString == uuidText.uppercased()
    }

    private static func evidenceIfPresent(_ path: String) throws -> RecoveryFileEvidence? {
        guard path.hasPrefix("/"),
              !path.contains("//"),
              !path.hasSuffix("/") else {
            throw AuditError.invalidFile
        }

        let components = path.split(separator: "/").map(String.init)
        guard components.count >= 2,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw AuditError.invalidFile
        }

        let leaf = components.last!
        let parentComponents = components.dropLast()

        var directoryFD = Darwin.open("/", directoryFlags)
        guard directoryFD >= 0 else { throw AuditError.unsafeDirectory }
        defer { Darwin.close(directoryFD) }

        for component in parentComponents {
            let nextFD = component.withCString {
                Darwin.openat(directoryFD, $0, directoryFlags)
            }
            guard nextFD >= 0 else {
                if errno == ENOENT { return nil }
                throw AuditError.unsafeDirectory
            }

            var info = stat()
            guard Darwin.fstat(nextFD, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == 0,
                  (info.st_mode & 0o022) == 0 else {
                Darwin.close(nextFD)
                throw AuditError.unsafeDirectory
            }

            Darwin.close(directoryFD)
            directoryFD = nextFD
        }

        var pathInfo = stat()
        let statResult = leaf.withCString {
            Darwin.fstatat(directoryFD, $0, &pathInfo, AT_SYMLINK_NOFOLLOW)
        }

        if statResult != 0 {
            if errno == ENOENT { return nil }
            throw AuditError.invalidFile
        }

        guard (pathInfo.st_mode & S_IFMT) == S_IFREG,
              pathInfo.st_uid == 0,
              (pathInfo.st_mode & 0o022) == 0,
              pathInfo.st_nlink == 1,
              pathInfo.st_size >= 0 else {
            throw AuditError.invalidFile
        }

        let fd = leaf.withCString {
            Darwin.openat(directoryFD, $0, fileFlags)
        }
        guard fd >= 0 else { throw AuditError.invalidFile }
        defer { Darwin.close(fd) }

        var before = stat()
        guard Darwin.fstat(fd, &before) == 0,
              before.st_dev == pathInfo.st_dev,
              before.st_ino == pathInfo.st_ino,
              before.st_size == pathInfo.st_size,
              before.st_nlink == 1 else {
            throw AuditError.fileChanged
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        while true {
            let count = buffer.withUnsafeMutableBufferPointer {
                Darwin.read(fd, $0.baseAddress, $0.count)
            }

            if count < 0 {
                if errno == EINTR { continue }
                throw AuditError.readFailed
            }
            if count == 0 { break }
            hasher.update(data: Data(buffer[0..<count]))
        }

        var after = stat()
        guard Darwin.fstat(fd, &after) == 0,
              after.st_dev == before.st_dev,
              after.st_ino == before.st_ino,
              after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else {
            throw AuditError.fileChanged
        }

        var finalPathInfo = stat()
        let finalPathResult = leaf.withCString {
            Darwin.fstatat(directoryFD, $0, &finalPathInfo, AT_SYMLINK_NOFOLLOW)
        }
        guard finalPathResult == 0,
              finalPathInfo.st_dev == after.st_dev,
              finalPathInfo.st_ino == after.st_ino else {
            throw AuditError.fileChanged
        }

        let digest = hasher.finalize()
        return RecoveryFileEvidence(
            sha256: digest.map { String(format: "%02x", $0) }.joined(),
            size: Int64(after.st_size),
            device: UInt64(after.st_dev),
            inode: UInt64(after.st_ino)
        )
    }

    private static func report(
        _ status: DriverInstallRecoveryStatus,
        record: DriverInstallJournalSnapshot? = nil,
        reason: String
    ) -> DriverInstallRecoveryReport {
        DriverInstallRecoveryReport(
            generatedAt: Date(),
            status: status,
            planID: record?.planID,
            phase: record?.phase.rawValue,
            targetPath: record?.targetPath,
            reason: reason,
            canExecute: false
        )
    }
}



private enum DriverInstallRecoveryExecutorError: Error {
    case unsupportedState
    case incompleteIdentity
    case inconsistentIdentity
}

/// 在固定 CLI 接受请求前处理可安全恢复的事务。
final class DriverInstallRecoveryExecutor: Sendable {
    static let shared = DriverInstallRecoveryExecutor()

    private let journal: DriverInstallTransactionJournal

    init(journal: DriverInstallTransactionJournal = .shared) {
        self.journal = journal
    }

    @discardableResult
    func runOnce() -> String {
        do {
            return try execute()
        } catch {
            return "恢复执行未完成，保留事务日志：\(error)"
        }
    }

    private func execute() throws -> String {
        guard let record = try journal.loadSnapshot() else {
            return "没有待恢复事务"
        }

        if let queue = record.queueCreation,
           record.schemaVersion == 5,
           record.phase == .prepared || record.phase == .installed
             || record.phase == .recoveryRequired || record.phase == .completed {
            return try confirmRecoveredQueue(record, queue: queue)
        }

        guard record.queueCreation == nil,
              record.phase == .rollbackStarted,
              record.schemaVersion == 5 else {
            return "当前事务不属于启动自动恢复范围"
        }

        if record.actionKind == "replaceFilter" {
            return try executeReplaceRecovery(record)
        }
        guard record.actionKind == "installFilter" else {
            return "当前事务不属于启动自动恢复范围"
        }

        guard record.schemaVersion == 5,
              record.originalTargetExists == false,
              record.backupPath == nil,
              record.restoreTemporaryPath == nil,
              record.installTemporaryPath == nil,
              let targetPath = record.targetPath,
              let quarantinePath = record.rollbackQuarantinePath,
              let installedHash = record.installedSHA256,
              let installedSize = record.installedSize,
              let installedDevice = record.installedDevice,
              let installedInode = record.installedInode,
              let pendingHash = record.pendingInstallSHA256,
              let pendingSize = record.pendingInstallSize,
              let pendingDevice = record.pendingInstallDevice,
              let pendingInode = record.pendingInstallInode else {
            throw DriverInstallRecoveryExecutorError.incompleteIdentity
        }

        guard installedHash.lowercased() == pendingHash.lowercased(),
              installedSize == pendingSize,
              installedDevice == pendingDevice,
              installedInode == pendingInode else {
            throw DriverInstallRecoveryExecutorError.inconsistentIdentity
        }

        guard installedHash.count == 64,
              installedHash.allSatisfy({ $0.isHexDigit }) else {
            throw DriverInstallRecoveryExecutorError.incompleteIdentity
        }

        let installed = DriverInstallAtomicResult(
            targetPath: targetPath,
            sha256: installedHash.lowercased(),
            size: installedSize,
            device: installedDevice,
            inode: installedInode
        )

        let hadPersistedIntent = record.recoveryOperation != nil

        if hadPersistedIntent {
            guard record.recoveryOperation == .cleanupQuarantine,
                  record.recoveryStage != nil,
                  record.recoveryTemporarySHA256 == nil,
                  record.recoveryTemporarySize == nil,
                  record.recoveryTemporaryDevice == nil,
                  record.recoveryTemporaryInode == nil else {
                throw DriverInstallRecoveryExecutorError.unsupportedState
            }
        } else {
            guard record.recoveryStage == nil,
                  record.recoveryTemporarySHA256 == nil,
                  record.recoveryTemporarySize == nil,
                  record.recoveryTemporaryDevice == nil,
                  record.recoveryTemporaryInode == nil else {
                throw DriverInstallRecoveryExecutorError.unsupportedState
            }

            // 必须先持久化恢复意图，再进行任何删除。
            try journal.beginRecovery(
                planID: record.planID,
                operation: .cleanupQuarantine
            )
        }

        let currentStage = hadPersistedIntent
            ? record.recoveryStage!
            : .intentRecorded

        switch currentStage {
        case .intentRecorded:
            // 先确认隔离文件存在且身份匹配，不允许缺失被视为成功。
            try DriverInstallAtomicRollback.cleanupQuarantine(
                installed,
                quarantinePath: quarantinePath,
                requireRootOwnership: true,
                allowAlreadyAbsent: false,
                verifyOnly: true
            )

            // 持久化清理阶段后，才允许执行删除。
            try journal.advanceRecoveryStage(
                planID: record.planID,
                to: .targetMutated
            )

            try DriverInstallAtomicRollback.cleanupQuarantine(
                installed,
                quarantinePath: quarantinePath,
                requireRootOwnership: true,
                allowAlreadyAbsent: false
            )

            try journal.advanceRecoveryStage(
                planID: record.planID,
                to: .cleanupComplete
            )

        case .targetMutated:
            // 清理阶段已持久化。允许处理删除前或删除后的崩溃重入。
            try DriverInstallAtomicRollback.cleanupQuarantine(
                installed,
                quarantinePath: quarantinePath,
                requireRootOwnership: true,
                allowAlreadyAbsent: true
            )
            try journal.advanceRecoveryStage(
                planID: record.planID,
                to: .cleanupComplete
            )

        case .temporaryReady:
            throw DriverInstallRecoveryExecutorError.unsupportedState

        case .cleanupComplete:
            try DriverInstallAtomicRollback.cleanupQuarantine(
                installed,
                quarantinePath: quarantinePath,
                requireRootOwnership: true,
                allowAlreadyAbsent: true
            )
        }

        // 文件状态确认完成后，才允许进入 rolledBack 终态。
        try journal.advance(planID: record.planID, to: .rolledBack)

        // Journal.clear 只允许 completed / rolledBack。
        try journal.clear(planID: record.planID)

        return "installFilter 隔离文件恢复清理完成"
    }

    private func confirmRecoveredQueue(
        _ record: DriverInstallJournalSnapshot,
        queue: InstallQueueConfiguration
    ) throws -> String {
        let hash = DriverResourceIntegrity.expectedFilterSHA256
        let isKeep = record.actionKind == "keepExistingFilter" && record.existingSHA256 == hash
        let isInstall = record.actionKind == "installFilter" && record.originalTargetExists == false
            && record.existingSHA256 == nil
        let ownership = record.createdQueueOwnership
        guard record.targetPath == DriverResourceIntegrity.expectedFilterInstallPath,
              record.expectedSHA256 == hash,
              record.backupPath == nil,
              record.recoveryOperation == nil,
              isKeep || isInstall,
              ownership != nil || (isKeep && record.queueCreationRequiresOwnership != true
                  && (record.phase == .recoveryRequired || record.phase == .completed)),
              record.phase != .prepared || isKeep,
              record.phase != .installed || isInstall else {
            throw DriverInstallRecoveryExecutorError.inconsistentIdentity
        }

        let queueName = try PrinterConfiguration.validatedQueueName(queue.queueName)
        _ = try ManualPrinterEndpoint.fromAdvancedURI(queue.deviceURI)
        let runner = CUPSQueueConfigurator.processRunner()
        guard CUPSQueueConfigurator.queueExists(queueName, runner: runner) == .exists,
              let uri = CUPSQueueConfigurator.readbackDeviceURI(queueName, runner: runner),
              PrinterDeviceURI.matches(uri, queue.deviceURI) else {
            throw DriverInstallRecoveryExecutorError.inconsistentIdentity
        }

        let filter = try DriverInstallAtomicInstaller.verifyExistingTarget(
            expectedSHA256: hash, requireRootOwnership: true
        )
        if isInstall {
            guard record.installedSHA256 == hash,
                  filter.size == record.installedSize, filter.device == record.installedDevice,
                  filter.inode == record.installedInode else {
                throw DriverInstallRecoveryExecutorError.inconsistentIdentity
            }
        }
        if let ownership {
            try ownership.persistVerifiedOwnership(for: queue)
        } else {
            let ppd = CUPSQueueConfigurator.installedPPDURL(queueName: queueName)
            guard DriverResourceIntegrity.isRegularFileWithoutSymlink(ppd),
                  DriverResourceIntegrity.sha256(of: ppd) == DriverResourceIntegrity.expectedPPDSHA256 else {
                throw CUPSQueueConfiguratorError.installedPPDMismatch
            }
        }

        if isInstall, let targetPath = record.targetPath {
            try ManagedQueueRecord.rememberInstalledFilter(DriverInstallAtomicResult(
                targetPath: targetPath, sha256: hash, size: filter.size, device: filter.device, inode: filter.inode
            ))
        }
        if record.phase != .completed {
            try journal.advance(planID: record.planID, to: .completed)
        }
        try journal.clear(planID: record.planID)
        return "已核验队列 \(queueName) 并完成事务"
    }

    private func executeReplaceRecovery(
        _ record: DriverInstallJournalSnapshot
    ) throws -> String {
        guard record.originalTargetExists == true,
              let targetPath = record.targetPath,
              targetPath == DriverResourceIntegrity.expectedFilterInstallPath,
              let backupPath = record.backupPath,
              let backupHash = record.backupSHA256,
              let backupSize = record.backupSize,
              let existingHash = record.existingSHA256,
              let originalSize = record.originalTargetSize,
              let originalDevice = record.originalTargetDevice,
              let originalInode = record.originalTargetInode,
              let temporaryPath = record.restoreTemporaryPath,
              let installedHash = record.installedSHA256,
              let installedSize = record.installedSize,
              let installedDevice = record.installedDevice,
              let installedInode = record.installedInode,
              backupHash.lowercased() == existingHash.lowercased(),
              backupSize == originalSize,
              installedHash.count == 64,
              installedHash.allSatisfy({ $0.isHexDigit }),
              existingHash.count == 64,
              existingHash.allSatisfy({ $0.isHexDigit }),
              installedInode > 0 else {
            throw DriverInstallRecoveryExecutorError.incompleteIdentity
        }

        let installed = DriverInstallAtomicResult(
            targetPath: targetPath,
            sha256: installedHash.lowercased(),
            size: installedSize,
            device: installedDevice,
            inode: installedInode
        )

        let stage: DriverInstallRecoveryStage
        if record.recoveryOperation != nil {
            guard record.recoveryOperation == .restoreOriginalFromBackup,
                  let persistedStage = record.recoveryStage else {
                throw DriverInstallRecoveryExecutorError.unsupportedState
            }
            stage = persistedStage
        } else {
            guard record.recoveryStage == nil,
                  record.recoveryTemporarySHA256 == nil,
                  record.recoveryTemporarySize == nil,
                  record.recoveryTemporaryDevice == nil,
                  record.recoveryTemporaryInode == nil else {
                throw DriverInstallRecoveryExecutorError.unsupportedState
            }
            try journal.beginRecovery(
                planID: record.planID,
                operation: .restoreOriginalFromBackup
            )
            stage = .intentRecorded
        }

        let restored: DriverInstallAtomicResult
        if stage == .intentRecorded {
            // intentRecorded 必须没有身份字段；未知临时文件绝不自动接管。
            guard record.recoveryTemporarySHA256 == nil,
                  record.recoveryTemporarySize == nil,
                  record.recoveryTemporaryDevice == nil,
                  record.recoveryTemporaryInode == nil else {
                throw DriverInstallRecoveryExecutorError.inconsistentIdentity
            }

            try DriverInstallAtomicInstaller.resumeRestoreFromBackup(
                targetPath: targetPath,
                temporaryPath: temporaryPath,
                backupPath: backupPath,
                installed: installed,
                expectedBackupSHA256: backupHash,
                expectedBackupSize: backupSize,
                restoredSHA256: existingHash,
                restoredSize: backupSize,
                restoredDevice: 0,
                restoredInode: 0,
                stage: .intentRecorded,
                requireRootOwnership: true
            )

            // 仅在恢复临时路径不存在时，才重新从备份生成临时文件。
            let result = try DriverInstallAtomicInstaller.restoreExisting(
                backupPath: backupPath,
                expectedBackupSHA256: backupHash,
                installed: installed,
                requireRootOwnership: true,
                temporaryName: URL(fileURLWithPath: temporaryPath).lastPathComponent,
                onTemporaryReady: { result in
                    try self.journal.recordRecoveryTemporary(
                        planID: record.planID,
                        sha256: result.sha256,
                        size: result.size,
                        device: result.device,
                        inode: result.inode
                    )
                    try self.journal.advanceRecoveryStage(
                        planID: record.planID,
                        to: .temporaryReady
                    )
                },
                onTargetMutated: {
                    try self.journal.advanceRecoveryStage(
                        planID: record.planID,
                        to: .targetMutated
                    )
                },
                onCleanupComplete: {
                    try self.journal.advanceRecoveryStage(
                        planID: record.planID,
                        to: .cleanupComplete
                    )
                }
            )
            restored = DriverInstallAtomicResult(
                targetPath: result.targetPath, sha256: result.sha256,
                size: result.size, device: result.device, inode: result.inode
            )
        } else {
            guard let restoreHash = record.recoveryTemporarySHA256,
                  let restoreSize = record.recoveryTemporarySize,
                  let restoreDevice = record.recoveryTemporaryDevice,
                  let restoreInode = record.recoveryTemporaryInode,
                  restoreHash.count == 64,
                  restoreHash.allSatisfy({ $0.isHexDigit }),
                  restoreHash.lowercased() == existingHash.lowercased(),
                  restoreSize == backupSize,
                  restoreInode > 0 else {
                throw DriverInstallRecoveryExecutorError.incompleteIdentity
            }

            try DriverInstallAtomicInstaller.resumeRestoreFromBackup(
                targetPath: targetPath,
                temporaryPath: temporaryPath,
                backupPath: backupPath,
                installed: installed,
                expectedBackupSHA256: backupHash,
                expectedBackupSize: backupSize,
                restoredSHA256: restoreHash,
                restoredSize: restoreSize,
                restoredDevice: restoreDevice,
                restoredInode: restoreInode,
                stage: stage,
                requireRootOwnership: true
            )

            switch stage {
            case .temporaryReady:
                try journal.advanceRecoveryStage(
                    planID: record.planID,
                    to: .targetMutated
                )
                try DriverInstallAtomicInstaller.resumeRestoreFromBackup(
                    targetPath: targetPath,
                    temporaryPath: temporaryPath,
                    backupPath: backupPath,
                    installed: installed,
                    expectedBackupSHA256: backupHash,
                    expectedBackupSize: backupSize,
                    restoredSHA256: restoreHash,
                    restoredSize: restoreSize,
                    restoredDevice: restoreDevice,
                    restoredInode: restoreInode,
                    stage: .targetMutated,
                    requireRootOwnership: true
                )
                try journal.advanceRecoveryStage(
                    planID: record.planID,
                    to: .cleanupComplete
                )

            case .targetMutated:
                try journal.advanceRecoveryStage(
                    planID: record.planID,
                    to: .cleanupComplete
                )

            case .cleanupComplete:
                break

            case .intentRecorded:
                throw DriverInstallRecoveryExecutorError.unsupportedState
            }
            restored = DriverInstallAtomicResult(
                targetPath: targetPath, sha256: restoreHash,
                size: restoreSize, device: restoreDevice, inode: restoreInode
            )
        }

        try ManagedQueueRecord.updateFilterOwnership(
            from: InstallTargetFileIdentity(
                targetPath: targetPath, sha256: existingHash.lowercased(),
                size: originalSize, device: originalDevice, inode: originalInode
            ),
            to: restored
        )
        // finishRecovery 已在同一次 Journal 更新中写入 rolledBack。
        try journal.finishRecovery(planID: record.planID)
        try journal.clear(planID: record.planID)
        return "replaceFilter 备份恢复已验证并完成"
    }
}

/// 固定 CLI 进程级启动恢复审计。
/// 进程启动后执行一次，后续门禁查询只读取缓存结果。
final class DriverInstallRecoveryStartupAudit: @unchecked Sendable {
    static let shared = DriverInstallRecoveryStartupAudit()

    private let lock = NSLock()
    private let auditOperation: () -> DriverInstallRecoveryReport
    private var cachedReport: DriverInstallRecoveryReport?

    init(
        auditOperation: @escaping () -> DriverInstallRecoveryReport = {
            DriverInstallRecoveryAuditor.audit()
        }
    ) {
        self.auditOperation = auditOperation
    }

    @discardableResult
    func runOnce() -> DriverInstallRecoveryReport {
        lock.lock()
        defer { lock.unlock() }

        if let cachedReport {
            return cachedReport
        }

        let report = auditOperation()
        cachedReport = report
        return report
    }

    /// 未完成启动审计时返回拒绝执行的报告，不在查询时临时启动审计。
    /// 已完成时把只读审计报告转换为执行门禁语义；原始缓存仍保持保守。
    func reportForGate() -> DriverInstallRecoveryReport {
        lock.lock()
        defer { lock.unlock() }

        let report = cachedReport ?? DriverInstallRecoveryReport(
            generatedAt: Date(),
            status: .manualIntervention,
            planID: nil,
            phase: nil,
            targetPath: nil,
            reason: "固定 CLI 启动恢复审计尚未完成，拒绝执行",
            canExecute: false
        )
        return report.executionGateReport
    }
}
