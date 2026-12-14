import Foundation
import Darwin

enum DriverInstallJournalPhase: String, Codable, Sendable {
    case prepared
    case backupCreating
    case backupReady
    case installing
    case installed
    case rollbackStarted
    case rolledBack
    case recoveryRequired
    case completed
    case failed
}

enum DriverInstallRecoveryOperation: String, Codable, Sendable {
    case discardInstallTemporary
    case removeInstalled
    case restoreOriginalBySwap
    case restoreOriginalFromBackup
    case cleanupQuarantine
    case cleanupRestoreTemporary
}

enum DriverInstallRecoveryStage: String, Codable, Sendable {
    case intentRecorded
    case temporaryReady
    case targetMutated
    case cleanupComplete
}

private struct DriverInstallJournalRecord: Codable {
    let schemaVersion: Int
    let planID: UUID
    let createdAt: Date
    var updatedAt: Date

    var phase: DriverInstallJournalPhase
    var actionKind: String?
    var targetPath: String?
    var expectedSHA256: String?
    var existingSHA256: String?

    var originalTargetExists: Bool?
    var originalTargetDevice: UInt64?
    var originalTargetInode: UInt64?
    var originalTargetSize: Int64?

    var pendingInstallSHA256: String?
    var pendingInstallSize: Int64?
    var pendingInstallDevice: UInt64?
    var pendingInstallInode: UInt64?

    var recoveryOperation: DriverInstallRecoveryOperation?
    var recoveryStage: DriverInstallRecoveryStage?
    var recoveryTemporarySHA256: String?
    var recoveryTemporarySize: Int64?
    var recoveryTemporaryDevice: UInt64?
    var recoveryTemporaryInode: UInt64?

    var backupPath: String?
    var backupSHA256: String?
    var backupSize: Int64?

    var rollbackQuarantinePath: String?
    var restoreTemporaryPath: String?
    var installTemporaryPath: String?

    var installedSHA256: String?
    var installedSize: Int64?
    var installedDevice: UInt64?
    var installedInode: UInt64?
    var queueCreation: InstallQueueConfiguration?
    var queueCreationRequiresOwnership: Bool?
    var createdQueueOwnership: ManagedQueueRecord?

    init(planID: UUID) {
        let now = Date()
        self.schemaVersion = 5
        self.planID = planID
        self.createdAt = now
        self.updatedAt = now
        self.phase = .prepared
    }
}

enum DriverInstallJournalError: Error {
    case directoryUnavailable(Int32)
    case directoryNotTrusted
    case recoveryRequired
    case createFailed(Int32)
    case writeFailed(Int32)
    case synchronizeFailed(Int32)
    case invalidRecord
    case recordMismatch
    case removeFailed(Int32)
    case renameFailed(Int32)
}


struct DriverInstallJournalSnapshot: Sendable {
    let schemaVersion: Int
    let planID: UUID
    let createdAt: Date
    let updatedAt: Date
    let phase: DriverInstallJournalPhase
    let actionKind: String?
    let targetPath: String?
    let expectedSHA256: String?
    let existingSHA256: String?
    let originalTargetExists: Bool?
    let originalTargetDevice: UInt64?
    let originalTargetInode: UInt64?
    let originalTargetSize: Int64?
    let pendingInstallSHA256: String?
    let pendingInstallSize: Int64?
    let pendingInstallDevice: UInt64?
    let pendingInstallInode: UInt64?
    let recoveryOperation: DriverInstallRecoveryOperation?
    let recoveryStage: DriverInstallRecoveryStage?
    let recoveryTemporarySHA256: String?
    let recoveryTemporarySize: Int64?
    let recoveryTemporaryDevice: UInt64?
    let recoveryTemporaryInode: UInt64?
    let backupPath: String?
    let backupSHA256: String?
    let backupSize: Int64?
    let rollbackQuarantinePath: String?
    let restoreTemporaryPath: String?
    let installTemporaryPath: String?
    let installedSHA256: String?
    let installedSize: Int64?
    let installedDevice: UInt64?
    let installedInode: UInt64?
    let queueCreation: InstallQueueConfiguration?
    var queueCreationRequiresOwnership: Bool? = nil
    var createdQueueOwnership: ManagedQueueRecord? = nil
}

final class DriverInstallTransactionJournal: Sendable {
    static let shared = DriverInstallTransactionJournal(
        directoryPath: "/private/var/db",
        expectedOwner: 0,
        expectedGroup: 0
    )

    private let directoryPath: String
    private let expectedOwner: uid_t
    private let expectedGroup: gid_t
    private let recordName = ".com.Manager.HPLaser102wDriver.transaction.json"
    private let maximumRecordSize = 64 * 1024

    init(directoryPath: String, expectedOwner: uid_t, expectedGroup: gid_t) {
        self.directoryPath = directoryPath
        self.expectedOwner = expectedOwner
        self.expectedGroup = expectedGroup
    }

    // 创建事务记录。记录通过临时文件原子发布，避免留下半截 JSON。
    func begin(planID: UUID) throws {
        let directoryFD = try openTrustedDirectory()
        defer { Darwin.close(directoryFD) }

        var existing = stat()
        if recordName.withCString({
            Darwin.fstatat(directoryFD, $0, &existing, AT_SYMLINK_NOFOLLOW)
        }) == 0 {
            throw DriverInstallJournalError.recoveryRequired
        }
        guard errno == ENOENT else {
            throw DriverInstallJournalError.invalidRecord
        }

        let record = DriverInstallJournalRecord(planID: planID)
        try publishNewRecord(record, directoryFD: directoryFD)
    }

    // 写入动作意图。备份路径必须在创建备份文件之前登记。
    func setAction(
        planID: UUID,
        actionKind: String,
        targetPath: String,
        expectedSHA256: String,
        existingSHA256: String?,
        backupPath: String?
    ) throws {
        try mutate(planID: planID) { record in
            let validHash: (String) -> Bool = { value in
                value.count == 64 &&
                value.allSatisfy { $0.isHexDigit }
            }

            guard record.phase == .prepared,
                  record.actionKind == nil,
                  record.targetPath == nil,
                  targetPath.hasPrefix("/"),
                  validHash(expectedSHA256) else {
                throw DriverInstallJournalError.invalidRecord
            }

            switch actionKind {
            case "installFilter":
                guard existingSHA256 == nil, backupPath == nil else {
                    throw DriverInstallJournalError.invalidRecord
                }
            case "replaceFilter":
                guard let existingSHA256,
                      validHash(existingSHA256),
                      let backupPath,
                      backupPath.hasPrefix("/") else {
                    throw DriverInstallJournalError.invalidRecord
                }
            case "keepExistingFilter":
                guard existingSHA256?.lowercased() == expectedSHA256.lowercased(),
                      backupPath == nil else {
                    throw DriverInstallJournalError.invalidRecord
                }
            default:
                throw DriverInstallJournalError.invalidRecord
            }

            record.actionKind = actionKind
            record.targetPath = targetPath
            record.expectedSHA256 = expectedSHA256.lowercased()
            record.existingSHA256 = existingSHA256?.lowercased()
            record.backupPath = backupPath
        }
    }

    func recordQueueCreation(planID: UUID, configuration: InstallQueueConfiguration) throws {
        try mutate(planID: planID) { record in
            guard record.queueCreation == nil,
                  record.phase == .installed
                    || (record.phase == .prepared && record.actionKind == "keepExistingFilter") else {
                throw DriverInstallJournalError.invalidRecord
            }
            record.queueCreation = configuration
            record.queueCreationRequiresOwnership = true
        }
    }

    func recordCreatedQueueOwnership(planID: UUID, ownership: ManagedQueueRecord) throws {
        try mutate(planID: planID) { record in
            guard let queue = record.queueCreation, record.queueCreationRequiresOwnership == true,
                  record.createdQueueOwnership == nil,
                  record.phase == .prepared || record.phase == .installed,
                  PrinterDeviceURI.matches(queue.deviceURI, ownership.deviceURI) else {
                throw DriverInstallJournalError.invalidRecord
            }
            record.createdQueueOwnership = ownership
        }
    }

    func clearQueueCreationAfterConfirmedAbsence(planID: UUID) throws {
        try mutate(planID: planID) { record in
            guard record.queueCreation != nil, record.createdQueueOwnership == nil,
                  record.phase == .installed
                    || (record.phase == .prepared && record.actionKind == "keepExistingFilter") else {
                throw DriverInstallJournalError.invalidRecord
            }
            record.queueCreation = nil
            record.queueCreationRequiresOwnership = nil
        }
    }

    func recordOriginalTarget(
        planID: UUID,
        metadata: DriverInstallFileMetadata?
    ) throws {
        try mutate(planID: planID) { record in
            guard (record.schemaVersion == 4 || record.schemaVersion == 5),
                  record.phase == .prepared,
                  record.targetPath != nil,
                  record.originalTargetExists == nil else {
                throw DriverInstallJournalError.invalidRecord
            }

            switch record.actionKind {
            case "installFilter":
                guard metadata == nil else {
                    throw DriverInstallJournalError.invalidRecord
                }
                record.originalTargetExists = false

            case "replaceFilter":
                guard let metadata,
                      metadata.inode > 0,
                      metadata.size >= 0 else {
                    throw DriverInstallJournalError.invalidRecord
                }
                record.originalTargetExists = true
                record.originalTargetDevice = metadata.device
                record.originalTargetInode = metadata.inode
                record.originalTargetSize = metadata.size

            default:
                throw DriverInstallJournalError.invalidRecord
            }
        }
    }

    func recordPendingInstall(
        planID: UUID,
        sha256: String,
        size: Int64,
        device: UInt64,
        inode: UInt64
    ) throws {
        try mutate(planID: planID) { record in
            guard (record.schemaVersion == 4 || record.schemaVersion == 5),
                  record.phase == .installing,
                  record.originalTargetExists != nil,
                  record.installTemporaryPath != nil,
                  record.pendingInstallSHA256 == nil,
                  sha256.count == 64,
                  sha256.allSatisfy({ $0.isHexDigit }),
                  size >= 0,
                  inode > 0 else {
                throw DriverInstallJournalError.invalidRecord
            }

            record.pendingInstallSHA256 = sha256.lowercased()
            record.pendingInstallSize = size
            record.pendingInstallDevice = device
            record.pendingInstallInode = inode
        }
    }


    // 在任何恢复文件操作之前，先持久化恢复意图。
    // 恢复执行器必须在文件操作前调用此接口。
    func beginRecovery(
        planID: UUID,
        operation: DriverInstallRecoveryOperation
    ) throws {
        try mutate(planID: planID) { record in
            let isFileMutation =
                record.actionKind == "installFilter" ||
                record.actionKind == "replaceFilter"

            guard record.schemaVersion == 5,
                  isFileMutation,
                  record.phase == .installing ||
                  record.phase == .installed ||
                  record.phase == .rollbackStarted ||
                  record.phase == .recoveryRequired,
                  record.recoveryOperation == nil,
                  record.recoveryStage == nil,
                  record.recoveryTemporarySHA256 == nil,
                  record.recoveryTemporarySize == nil,
                  record.recoveryTemporaryDevice == nil,
                  record.recoveryTemporaryInode == nil else {
                throw DriverInstallJournalError.invalidRecord
            }

            switch operation {
            case .discardInstallTemporary:
                guard record.installTemporaryPath != nil else {
                    throw DriverInstallJournalError.invalidRecord
                }

            case .removeInstalled:
                guard record.pendingInstallSHA256 != nil ||
                      record.installedSHA256 != nil else {
                    throw DriverInstallJournalError.invalidRecord
                }

            case .restoreOriginalBySwap:
                guard record.actionKind == "replaceFilter",
                      record.installTemporaryPath != nil,
                      record.backupPath != nil else {
                    throw DriverInstallJournalError.invalidRecord
                }

            case .restoreOriginalFromBackup:
                guard record.actionKind == "replaceFilter",
                      record.backupPath != nil,
                      record.restoreTemporaryPath != nil,
                      record.backupSHA256 != nil else {
                    throw DriverInstallJournalError.invalidRecord
                }

            case .cleanupQuarantine:
                guard record.rollbackQuarantinePath != nil else {
                    throw DriverInstallJournalError.invalidRecord
                }

            case .cleanupRestoreTemporary:
                guard record.restoreTemporaryPath != nil else {
                    throw DriverInstallJournalError.invalidRecord
                }
            }

            record.recoveryOperation = operation
            record.recoveryStage = .intentRecorded
        }
    }

    // 登记从备份复制生成的恢复临时文件身份。
    // 必须先有恢复意图，且临时文件已经完成复制、校验和 fsync。
    func recordRecoveryTemporary(
        planID: UUID,
        sha256: String,
        size: Int64,
        device: UInt64,
        inode: UInt64
    ) throws {
        try mutate(planID: planID) { record in
            guard record.schemaVersion == 5,
                  record.recoveryOperation == .restoreOriginalFromBackup,
                  record.recoveryStage == .intentRecorded,
                  record.restoreTemporaryPath != nil,
                  record.recoveryTemporarySHA256 == nil,
                  record.recoveryTemporarySize == nil,
                  record.recoveryTemporaryDevice == nil,
                  record.recoveryTemporaryInode == nil,
                  sha256.count == 64,
                  sha256.allSatisfy({ $0.isHexDigit }),
                  size >= 0,
                  inode > 0 else {
                throw DriverInstallJournalError.invalidRecord
            }

            record.recoveryTemporarySHA256 = sha256.lowercased()
            record.recoveryTemporarySize = size
            record.recoveryTemporaryDevice = device
            record.recoveryTemporaryInode = inode
        }
    }

    // 只允许按顺序推进恢复阶段。
    // 调用方必须在对应文件操作及目录 fsync 成功后推进阶段。
    func advanceRecoveryStage(
        planID: UUID,
        to stage: DriverInstallRecoveryStage
    ) throws {
        try mutate(planID: planID) { record in
            guard record.schemaVersion == 5,
                  let operation = record.recoveryOperation,
                  let current = record.recoveryStage else {
                throw DriverInstallJournalError.invalidRecord
            }

            let allowed: Bool

            switch (current, stage) {
            case (.intentRecorded, .temporaryReady):
                allowed =
                    operation == .restoreOriginalFromBackup &&
                    record.recoveryTemporarySHA256 != nil &&
                    record.recoveryTemporarySize != nil &&
                    record.recoveryTemporaryDevice != nil &&
                    record.recoveryTemporaryInode != nil

            case (.intentRecorded, .targetMutated):
                // 不需要新建恢复临时文件的操作可以直接完成目标变更。
                allowed = operation != .restoreOriginalFromBackup

            case (.temporaryReady, .targetMutated):
                allowed =
                    operation == .restoreOriginalFromBackup &&
                    record.recoveryTemporarySHA256 != nil &&
                    record.recoveryTemporarySize != nil &&
                    record.recoveryTemporaryDevice != nil &&
                    record.recoveryTemporaryInode != nil

            case (.targetMutated, .cleanupComplete):
                allowed = true

            default:
                allowed = false
            }

            guard allowed else {
                throw DriverInstallJournalError.invalidRecord
            }

            record.recoveryStage = stage
        }
    }

    // 恢复文件操作及目录同步全部完成后，清除恢复子事务状态。
    // 必须先到 cleanupComplete，不能提前丢弃恢复身份记录。
    func finishRecovery(planID: UUID) throws {
        try mutate(planID: planID) { record in
            guard record.schemaVersion == 5,
                  record.recoveryOperation == .restoreOriginalFromBackup,
                  record.recoveryStage == .cleanupComplete,
                  record.recoveryTemporarySHA256 != nil,
                  record.recoveryTemporarySize != nil,
                  record.recoveryTemporaryDevice != nil,
                  record.recoveryTemporaryInode != nil else {
                throw DriverInstallJournalError.invalidRecord
            }

            // 与清除恢复子事务同次持久化主事务终态，消除两次写入间的崩溃窗口。
            record.phase = .rolledBack
            record.recoveryOperation = nil
            record.recoveryStage = nil
            record.recoveryTemporarySHA256 = nil
            record.recoveryTemporarySize = nil
            record.recoveryTemporaryDevice = nil
            record.recoveryTemporaryInode = nil
        }
    }

    func advance(
        planID: UUID,
        to phase: DriverInstallJournalPhase
    ) throws {
        try mutate(planID: planID) { record in
            let action = record.actionKind

            let isInstall = action == "installFilter"
            let isReplace = action == "replaceFilter"
            let isKeep = action == "keepExistingFilter"
            let isFileMutation = isInstall || isReplace

            let allowed: Bool

            switch (record.phase, phase) {
            case (.prepared, .backupCreating):
                allowed = isReplace

            case (.prepared, .installing):
                allowed = isInstall

            case (.prepared, .failed):
                // 计划尚未绑定操作时，也可能因不支持的操作或目标校验失败而终止。
                allowed = action == nil || isInstall || isReplace || isKeep

            case (.prepared, .recoveryRequired):
                // setAction 持久化失败时必须保留事务，不能清除日志。
                allowed = true

            case (.backupCreating, .recoveryRequired),
                 (.backupReady, .recoveryRequired):
                allowed = isReplace

            case (.backupReady, .installing):
                allowed = isReplace

            case (.installing, .installed):
                allowed = isFileMutation

            case (.installing, .failed):
                allowed = isInstall

            case (.installing, .recoveryRequired):
                allowed = isFileMutation

            case (.installed, .rollbackStarted),
                 (.installed, .completed),
                 (.installed, .recoveryRequired):
                allowed = isFileMutation

            case (.rollbackStarted, .rolledBack),
                 (.rollbackStarted, .recoveryRequired),
                 (.rolledBack, .rolledBack),
                 (.rolledBack, .recoveryRequired):
                allowed = isFileMutation

            case (.completed, .recoveryRequired),
                 (.failed, .recoveryRequired),
                 (.recoveryRequired, .recoveryRequired):
                allowed = true

            case (.prepared, .completed):
                // 只有 keep-existing 无文件变更事务可以直接完成。
                allowed = isKeep

            case (.recoveryRequired, .completed):
                allowed = record.queueCreation != nil && (isKeep || (isInstall && record.createdQueueOwnership != nil))

            default:
                allowed = false
            }

            guard allowed else {
                throw DriverInstallJournalError.invalidRecord
            }

            record.phase = phase
        }
    }

    func recordBackup(
        planID: UUID,
        path: String,
        sha256: String,
        size: Int64
    ) throws {
        try mutate(planID: planID) { record in
            guard record.phase == .backupCreating,
                  record.actionKind == "replaceFilter",
                  record.backupPath == path,
                  path.hasPrefix("/"),
                  sha256.count == 64,
                  sha256.allSatisfy({ $0.isHexDigit }),
                  size >= 0 else {
                throw DriverInstallJournalError.invalidRecord
            }
            record.backupPath = path
            record.backupSHA256 = sha256
            record.backupSize = size
            record.phase = .backupReady
        }
    }

    // 与 RecoveryAuditor 使用相同的 sibling + canonical UUID 命名规则。
    private static func isValidSiblingArtifactPath(
        _ path: String,
        targetPath: String,
        kind: String
    ) -> Bool {
        guard path.hasPrefix("/"),
              !path.contains("//"),
              !path.hasSuffix("/") else {
            return false
        }

        let targetURL = URL(fileURLWithPath: targetPath)
        let artifactURL = URL(fileURLWithPath: path)
        let parent = targetURL.deletingLastPathComponent().path

        guard artifactURL.deletingLastPathComponent().path == parent else {
            return false
        }

        let prefix = ".\(targetURL.lastPathComponent).\(kind)."
        let leaf = artifactURL.lastPathComponent

        guard leaf.hasPrefix(prefix) else {
            return false
        }

        let uuidText = String(leaf.dropFirst(prefix.count))
        return UUID(uuidString: uuidText)?.uuidString == uuidText.uppercased()
    }

    func setInstallTemporaryPath(
        planID: UUID,
        path: String
    ) throws {
        try mutate(planID: planID) { record in
            let expectedPhase: DriverInstallJournalPhase

            switch record.actionKind {
            case "installFilter":
                expectedPhase = .prepared
            case "replaceFilter":
                expectedPhase = .backupReady
            default:
                throw DriverInstallJournalError.invalidRecord
            }

            guard record.phase == expectedPhase,
                  let targetPath = record.targetPath,
                  record.installTemporaryPath == nil,
                  Self.isValidSiblingArtifactPath(
                    path,
                    targetPath: targetPath,
                    kind: "install"
                  ) else {
                throw DriverInstallJournalError.invalidRecord
            }

            record.installTemporaryPath = path
        }
    }

    func setRollbackArtifacts(
        planID: UUID,
        quarantinePath: String?,
        restoreTemporaryPath: String?
    ) throws {
        try mutate(planID: planID) { record in
            guard record.phase == .installed,
                  let targetPath = record.targetPath,
                  record.installedSHA256 != nil,
                  record.installedSize != nil,
                  record.installedDevice != nil,
                  record.installedInode != nil,
                  record.rollbackQuarantinePath == nil,
                  record.restoreTemporaryPath == nil else {
                throw DriverInstallJournalError.invalidRecord
            }

            switch record.actionKind {
            case "installFilter":
                guard let quarantinePath,
                      restoreTemporaryPath == nil,
                      Self.isValidSiblingArtifactPath(
                        quarantinePath,
                        targetPath: targetPath,
                        kind: "rollback"
                      ) else {
                    throw DriverInstallJournalError.invalidRecord
                }

            case "replaceFilter":
                guard quarantinePath == nil,
                      let restoreTemporaryPath,
                      Self.isValidSiblingArtifactPath(
                        restoreTemporaryPath,
                        targetPath: targetPath,
                        kind: "restore"
                      ) else {
                    throw DriverInstallJournalError.invalidRecord
                }

            default:
                throw DriverInstallJournalError.invalidRecord
            }

            record.rollbackQuarantinePath = quarantinePath
            record.restoreTemporaryPath = restoreTemporaryPath
        }
    }

    func recordInstalled(
        planID: UUID,
        sha256: String,
        size: Int64,
        device: UInt64,
        inode: UInt64
    ) throws {
        try mutate(planID: planID) { record in
            guard record.phase == .installing,
                  (record.actionKind == "installFilter" ||
                   record.actionKind == "replaceFilter"),
                  record.originalTargetExists != nil,
                  record.pendingInstallSHA256 == sha256.lowercased(),
                  record.pendingInstallSize == size,
                  record.pendingInstallDevice == device,
                  record.pendingInstallInode == inode,
                  sha256.count == 64,
                  sha256.allSatisfy({ $0.isHexDigit }),
                  size >= 0,
                  inode > 0 else {
                throw DriverInstallJournalError.invalidRecord
            }

            record.installedSHA256 = sha256.lowercased()
            record.installedSize = size
            record.installedDevice = device
            record.installedInode = inode
            record.phase = .installed
        }
    }

    func clear(planID: UUID) throws {
        let directoryFD = try openTrustedDirectory()
        defer { Darwin.close(directoryFD) }

        let (record, info, fd) = try readRecord(directoryFD: directoryFD)
        defer { Darwin.close(fd) }

        guard record.planID == planID else {
            throw DriverInstallJournalError.recordMismatch
        }

        guard record.phase == .completed ||
              record.phase == .rolledBack else {
            throw DriverInstallJournalError.invalidRecord
        }

        var pathInfo = stat()
        let pathCheck = recordName.withCString {
            Darwin.fstatat(directoryFD, $0, &pathInfo, AT_SYMLINK_NOFOLLOW)
        }

        guard pathCheck == 0,
              pathInfo.st_dev == info.st_dev,
              pathInfo.st_ino == info.st_ino else {
            throw DriverInstallJournalError.invalidRecord
        }

        let result = recordName.withCString {
            Darwin.unlinkat(directoryFD, $0, 0)
        }

        guard result == 0 else {
            throw DriverInstallJournalError.removeFailed(errno)
        }

        guard Darwin.fsync(directoryFD) == 0 else {
            throw DriverInstallJournalError.synchronizeFailed(errno)
        }
    }


    // 只读加载经过身份校验的事务快照，不向调用方暴露可变 Journal Record。
    func loadSnapshot() throws -> DriverInstallJournalSnapshot? {
        let directoryFD = try openTrustedDirectory()
        defer { Darwin.close(directoryFD) }

        var pathInfo = stat()
        let result = recordName.withCString {
            Darwin.fstatat(directoryFD, $0, &pathInfo, AT_SYMLINK_NOFOLLOW)
        }

        if result != 0 {
            if errno == ENOENT { return nil }
            throw DriverInstallJournalError.invalidRecord
        }

        let (record, _, fd) = try readRecord(directoryFD: directoryFD)
        defer { Darwin.close(fd) }

        guard record.createdAt <= Date(),
              record.updatedAt >= record.createdAt else {
            throw DriverInstallJournalError.invalidRecord
        }

        return DriverInstallJournalSnapshot(
            schemaVersion: record.schemaVersion,
            planID: record.planID,
            createdAt: record.createdAt,
            updatedAt: record.updatedAt,
            phase: record.phase,
            actionKind: record.actionKind,
            targetPath: record.targetPath,
            expectedSHA256: record.expectedSHA256,
            existingSHA256: record.existingSHA256,
            originalTargetExists: record.originalTargetExists,
            originalTargetDevice: record.originalTargetDevice,
            originalTargetInode: record.originalTargetInode,
            originalTargetSize: record.originalTargetSize,
            pendingInstallSHA256: record.pendingInstallSHA256,
            pendingInstallSize: record.pendingInstallSize,
            pendingInstallDevice: record.pendingInstallDevice,
            pendingInstallInode: record.pendingInstallInode,
            recoveryOperation: record.recoveryOperation,
            recoveryStage: record.recoveryStage,
            recoveryTemporarySHA256: record.recoveryTemporarySHA256,
            recoveryTemporarySize: record.recoveryTemporarySize,
            recoveryTemporaryDevice: record.recoveryTemporaryDevice,
            recoveryTemporaryInode: record.recoveryTemporaryInode,
            backupPath: record.backupPath,
            backupSHA256: record.backupSHA256,
            backupSize: record.backupSize,
            rollbackQuarantinePath: record.rollbackQuarantinePath,
            restoreTemporaryPath: record.restoreTemporaryPath,
            installTemporaryPath: record.installTemporaryPath,
            installedSHA256: record.installedSHA256,
            installedSize: record.installedSize,
            installedDevice: record.installedDevice,
            installedInode: record.installedInode,
            queueCreation: record.queueCreation,
            queueCreationRequiresOwnership: record.queueCreationRequiresOwnership,
            createdQueueOwnership: record.createdQueueOwnership
        )
    }

    func hasPendingRecovery() throws -> Bool {
        let directoryFD = try openTrustedDirectory()
        defer { Darwin.close(directoryFD) }

        var pathInfo = stat()
        let result = recordName.withCString {
            Darwin.fstatat(directoryFD, $0, &pathInfo, AT_SYMLINK_NOFOLLOW)
        }

        if result != 0 {
            if errno == ENOENT { return false }
            throw DriverInstallJournalError.invalidRecord
        }

        let (record, _, fd) = try readRecord(directoryFD: directoryFD)
        defer { Darwin.close(fd) }

        guard (record.schemaVersion == 2 ||
               record.schemaVersion == 3 ||
               (record.schemaVersion == 4 || record.schemaVersion == 5)),
              record.createdAt <= Date(),
              record.updatedAt >= record.createdAt else {
            throw DriverInstallJournalError.invalidRecord
        }

        // 只有已完成的事务才允许不再阻断。
        // 其他所有阶段，包括 failed，都保守要求恢复审查。
        return record.phase != .completed &&
               record.phase != .rolledBack
    }

    private func mutate(
        planID: UUID,
        _ change: (inout DriverInstallJournalRecord) throws -> Void
    ) throws {
        let directoryFD = try openTrustedDirectory()
        defer { Darwin.close(directoryFD) }

        var (record, oldInfo, fd) = try readRecord(directoryFD: directoryFD)
        defer { Darwin.close(fd) }

        guard record.planID == planID else {
            throw DriverInstallJournalError.recordMismatch
        }

        try change(&record)
        record.updatedAt = Date()

        var currentPathInfo = stat()
        let pathCheck = recordName.withCString {
            Darwin.fstatat(
                directoryFD,
                $0,
                &currentPathInfo,
                AT_SYMLINK_NOFOLLOW
            )
        }

        guard pathCheck == 0,
              currentPathInfo.st_dev == oldInfo.st_dev,
              currentPathInfo.st_ino == oldInfo.st_ino else {
            throw DriverInstallJournalError.invalidRecord
        }

        try replaceRecord(record, directoryFD: directoryFD)
    }

    private func readRecord(
        directoryFD: Int32
    ) throws -> (DriverInstallJournalRecord, stat, Int32) {
        let fd = recordName.withCString {
            Darwin.openat(
                directoryFD,
                $0,
                O_RDONLY | O_NOFOLLOW | O_CLOEXEC
            )
        }

        guard fd >= 0 else {
            throw DriverInstallJournalError.invalidRecord
        }

        var keepFD = false
        defer {
            if !keepFD { Darwin.close(fd) }
        }

        var initialInfo = stat()
        guard Darwin.fstat(fd, &initialInfo) == 0,
              (initialInfo.st_mode & S_IFMT) == S_IFREG,
              initialInfo.st_uid == expectedOwner,
              initialInfo.st_gid == expectedGroup,
              (initialInfo.st_mode & 0o077) == 0,
              initialInfo.st_nlink == 1,
              initialInfo.st_size >= 0,
              initialInfo.st_size <= maximumRecordSize else {
            throw DriverInstallJournalError.invalidRecord
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)

        while true {
            let count = buffer.withUnsafeMutableBufferPointer {
                Darwin.read(fd, $0.baseAddress, $0.count)
            }

            if count < 0 {
                if errno == EINTR { continue }
                throw DriverInstallJournalError.invalidRecord
            }
            if count == 0 { break }

            data.append(contentsOf: buffer[0..<count])
            guard data.count <= maximumRecordSize else {
                throw DriverInstallJournalError.invalidRecord
            }
        }

        guard let record = try? JSONDecoder().decode(
            DriverInstallJournalRecord.self,
            from: data
        ), (record.schemaVersion == 2 ||
              record.schemaVersion == 3 ||
              (record.schemaVersion == 4 || record.schemaVersion == 5)),
           record.createdAt <= Date(),
           record.updatedAt >= record.createdAt else {
            throw DriverInstallJournalError.invalidRecord
        }

        var finalInfo = stat()
        guard Darwin.fstat(fd, &finalInfo) == 0,
              finalInfo.st_dev == initialInfo.st_dev,
              finalInfo.st_ino == initialInfo.st_ino,
              finalInfo.st_size == initialInfo.st_size,
              finalInfo.st_nlink == 1 else {
            throw DriverInstallJournalError.invalidRecord
        }

        var pathInfo = stat()
        let pathResult = recordName.withCString {
            Darwin.fstatat(
                directoryFD,
                $0,
                &pathInfo,
                AT_SYMLINK_NOFOLLOW
            )
        }

        guard pathResult == 0,
              pathInfo.st_dev == finalInfo.st_dev,
              pathInfo.st_ino == finalInfo.st_ino else {
            throw DriverInstallJournalError.invalidRecord
        }

        keepFD = true
        return (record, finalInfo, fd)
    }

    private func publishNewRecord(
        _ record: DriverInstallJournalRecord,
        directoryFD: Int32
    ) throws {
        let temporaryName = ".hplaser-journal-\(UUID().uuidString).tmp"
        try writeTemporaryAndRename(
            record,
            temporaryName: temporaryName,
            directoryFD: directoryFD,
            replacing: false
        )
    }

    private func replaceRecord(
        _ record: DriverInstallJournalRecord,
        directoryFD: Int32
    ) throws {
        let temporaryName = ".hplaser-journal-\(UUID().uuidString).tmp"
        try writeTemporaryAndRename(
            record,
            temporaryName: temporaryName,
            directoryFD: directoryFD,
            replacing: true
        )
    }

    private func writeTemporaryAndRename(
        _ record: DriverInstallJournalRecord,
        temporaryName: String,
        directoryFD: Int32,
        replacing: Bool
    ) throws {
        let data = try JSONEncoder().encode(record)
        guard data.count <= maximumRecordSize else {
            throw DriverInstallJournalError.invalidRecord
        }

        let fd = temporaryName.withCString {
            Darwin.openat(
                directoryFD,
                $0,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                mode_t(0o600)
            )
        }

        guard fd >= 0 else {
            throw DriverInstallJournalError.createFailed(errno)
        }

        var keepTemporary = false
        defer {
            Darwin.close(fd)
            if !keepTemporary {
                temporaryName.withCString {
                    _ = Darwin.unlinkat(directoryFD, $0, 0)
                }
            }
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                throw DriverInstallJournalError.writeFailed(EINVAL)
            }

            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(
                    fd,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset
                )

                if written < 0 {
                    if errno == EINTR { continue }
                    throw DriverInstallJournalError.writeFailed(errno)
                }

                guard written > 0 else {
                    throw DriverInstallJournalError.writeFailed(EIO)
                }

                offset += written
            }
        }

        guard Darwin.fchmod(fd, mode_t(0o600)) == 0,
              Darwin.fchown(fd, expectedOwner, expectedGroup) == 0 else {
            throw DriverInstallJournalError.writeFailed(errno)
        }

        guard Darwin.fsync(fd) == 0 else {
            throw DriverInstallJournalError.synchronizeFailed(errno)
        }

        if replacing {
            // 调用方已核验旧记录身份；rename 在同一目录内原子替换。
            let result = temporaryName.withCString { temp in
                recordName.withCString { target in
                    Darwin.renameat(directoryFD, temp, directoryFD, target)
                }
            }
            guard result == 0 else {
                throw DriverInstallJournalError.renameFailed(errno)
            }
        } else {
            // begin 使用硬链接发布，确保不会覆盖意外出现的正式记录。
            let result = temporaryName.withCString { temp in
                recordName.withCString { target in
                    Darwin.linkat(directoryFD, temp, directoryFD, target, 0)
                }
            }
            guard result == 0 else {
                if errno == EEXIST {
                    throw DriverInstallJournalError.recoveryRequired
                }
                throw DriverInstallJournalError.renameFailed(errno)
            }

            let unlinkResult = temporaryName.withCString {
                Darwin.unlinkat(directoryFD, $0, 0)
            }
            guard unlinkResult == 0 else {
                throw DriverInstallJournalError.removeFailed(errno)
            }
        }

        keepTemporary = true

        guard Darwin.fsync(directoryFD) == 0 else {
            throw DriverInstallJournalError.synchronizeFailed(errno)
        }
    }

    private func openTrustedDirectory() throws -> Int32 {
        let fd = directoryPath.withCString {
            Darwin.open(
                $0,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
        }

        guard fd >= 0 else {
            throw DriverInstallJournalError.directoryUnavailable(errno)
        }

        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == expectedOwner,
              info.st_gid == expectedGroup,
              (info.st_mode & 0o022) == 0 else {
            Darwin.close(fd)
            throw DriverInstallJournalError.directoryNotTrusted
        }

        return fd
    }
}
