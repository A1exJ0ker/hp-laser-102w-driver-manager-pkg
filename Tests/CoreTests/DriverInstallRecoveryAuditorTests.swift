import XCTest
import Darwin

final class DriverInstallRecoveryAuditorTests: XCTestCase {
    private let expectedHash = String(repeating: "a", count: 64)
    private let oldHash = String(repeating: "b", count: 64)
    private let backupPath = "/private/tmp/.filter.backup.11111111-1111-1111-1111-111111111111"

    private func evidence(
        hash: String,
        size: Int64 = 100,
        device: UInt64 = 1,
        inode: UInt64 = 10
    ) -> RecoveryFileEvidence {
        RecoveryFileEvidence(
            sha256: hash,
            size: size,
            device: device,
            inode: inode
        )
    }

    private func makeSnapshot(
        phase: DriverInstallJournalPhase,
        action: String = "installFilter",
        backup: Bool = false,
        schemaVersion: Int = 3,
        originalTargetExists: Bool? = nil,
        installed: Bool = true
    ) -> DriverInstallJournalSnapshot {
        DriverInstallJournalSnapshot(
            schemaVersion: schemaVersion,
            planID: UUID(),
            createdAt: Date(),
            updatedAt: Date(),
            phase: phase,
            actionKind: action,
            targetPath: "/private/tmp/filter",
            expectedSHA256: expectedHash,
            existingSHA256: backup ? oldHash : nil,
            originalTargetExists: originalTargetExists,
            originalTargetDevice: nil,
            originalTargetInode: nil,
            originalTargetSize: nil,
            pendingInstallSHA256: nil,
            pendingInstallSize: nil,
            pendingInstallDevice: nil,
            pendingInstallInode: nil,
            recoveryOperation: nil,
            recoveryStage: nil,
            recoveryTemporarySHA256: nil,
            recoveryTemporarySize: nil,
            recoveryTemporaryDevice: nil,
            recoveryTemporaryInode: nil,
            backupPath: backup ? backupPath : nil,
            backupSHA256: backup ? oldHash : nil,
            backupSize: backup ? 50 : nil,
            rollbackQuarantinePath: nil,
            restoreTemporaryPath: nil,
            installTemporaryPath: nil,
            installedSHA256: installed ? expectedHash : nil,
            installedSize: installed ? 100 : nil,
            installedDevice: installed ? 1 : nil,
            installedInode: installed ? 10 : nil,
            queueCreation: nil
        )
    }

    func testCompletedInstallRequiresMatchingInstalledIdentity() {
        let result = DriverInstallRecoveryAuditor.auditTerminalRecord(
            record: makeSnapshot(phase: .completed),
            target: evidence(hash: expectedHash),
            backup: nil,
            installTemporary: nil,
            quarantine: nil,
            restoreTemporary: nil
        )

        XCTAssertEqual(result?.status, .confirmedCompleted)
        XCTAssertEqual(result?.canExecute, false)
    }

    func testCompletedInstallRejectsInodeMismatch() {
        let result = DriverInstallRecoveryAuditor.auditTerminalRecord(
            record: makeSnapshot(phase: .completed),
            target: evidence(hash: expectedHash, inode: 99),
            backup: nil,
            installTemporary: nil,
            quarantine: nil,
            restoreTemporary: nil
        )

        XCTAssertEqual(result?.status, .manualIntervention)
    }

    func testCompletedReplaceRequiresValidBackup() {
        let result = DriverInstallRecoveryAuditor.auditTerminalRecord(
            record: makeSnapshot(phase: .completed, action: "replaceFilter", backup: true),
            target: evidence(hash: expectedHash),
            backup: evidence(hash: oldHash, size: 50),
            installTemporary: nil,
            quarantine: nil,
            restoreTemporary: nil
        )

        XCTAssertEqual(result?.status, .confirmedCompleted)
    }

    func testRolledBackReplaceRequiresOriginalTargetAndBackup() {
        let result = DriverInstallRecoveryAuditor.auditTerminalRecord(
            record: makeSnapshot(phase: .rolledBack, action: "replaceFilter", backup: true),
            target: evidence(hash: oldHash, size: 50),
            backup: evidence(hash: oldHash, size: 50),
            installTemporary: nil,
            quarantine: nil,
            restoreTemporary: nil
        )

        XCTAssertEqual(result?.status, .confirmedCompleted)
    }

    func testTerminalRecordRejectsResidualTemporaryArtifact() {
        let result = DriverInstallRecoveryAuditor.auditTerminalRecord(
            record: makeSnapshot(phase: .completed),
            target: evidence(hash: expectedHash),
            backup: nil,
            installTemporary: evidence(hash: expectedHash),
            quarantine: nil,
            restoreTemporary: nil
        )

        XCTAssertEqual(result?.status, .manualIntervention)
    }
}


extension DriverInstallRecoveryAuditorTests {

    private func makeJournal() throws -> (
        journal: DriverInstallTransactionJournal,
        directory: URL
    ) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HPLaserJournalTests-\(UUID().uuidString)")

        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )

        guard Darwin.chown(directory.path, getuid(), getgid()) == 0,
              Darwin.chmod(directory.path, 0o700) == 0 else {
            try? FileManager.default.removeItem(at: directory)
            throw NSError(
                domain: "DriverInstallRecoveryAuditorTests",
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "无法设置测试目录权限"]
            )
        }

        let journal = DriverInstallTransactionJournal(
            directoryPath: directory.path,
            expectedOwner: getuid(),
            expectedGroup: getgid()
        )

        return (journal, directory)
    }

    private func removeDirectory(_ directory: URL) {
        try? FileManager.default.removeItem(at: directory)
    }

    func testIllegalPhaseJumpIsRejected() throws {
        let context = try makeJournal()
        defer { removeDirectory(context.directory) }

        let planID = UUID()
        try context.journal.begin(planID: planID)

        XCTAssertThrowsError(
            try context.journal.advance(planID: planID, to: .installed)
        )

        XCTAssertEqual(
            try context.journal.loadSnapshot()?.phase,
            .prepared
        )
    }

    func testPreparedCannotCompleteWithoutAction() throws {
        let context = try makeJournal()
        defer { removeDirectory(context.directory) }

        let planID = UUID()
        try context.journal.begin(planID: planID)

        XCTAssertThrowsError(
            try context.journal.advance(planID: planID, to: .completed)
        )

        XCTAssertEqual(
            try context.journal.loadSnapshot()?.phase,
            .prepared
        )
    }

    func testFuzzyActionNameIsRejected() throws {
        let context = try makeJournal()
        defer { removeDirectory(context.directory) }

        let planID = UUID()
        try context.journal.begin(planID: planID)

        XCTAssertThrowsError(
            try context.journal.setAction(
                planID: planID,
                actionKind: "custom-installFilter-extra",
                targetPath: "/tmp/target",
                expectedSHA256: String(repeating: "a", count: 64),
                existingSHA256: nil,
                backupPath: nil
            )
        )

        XCTAssertNil(try context.journal.loadSnapshot()?.actionKind)
    }

    func testRecordInstalledRequiresInstallingPhase() throws {
        let context = try makeJournal()
        defer { removeDirectory(context.directory) }

        let planID = UUID()
        try context.journal.begin(planID: planID)

        try context.journal.setAction(
            planID: planID,
            actionKind: "installFilter",
            targetPath: "/tmp/target",
            expectedSHA256: String(repeating: "a", count: 64),
            existingSHA256: nil,
            backupPath: nil
        )

        XCTAssertThrowsError(
            try context.journal.recordInstalled(
                planID: planID,
                sha256: String(repeating: "a", count: 64),
                size: 100,
                device: 1,
                inode: 1
            )
        )

        XCTAssertEqual(
            try context.journal.loadSnapshot()?.phase,
            .prepared
        )
    }

    func testRecoveryRequiredCanBeRecordedFromTerminalPhase() throws {
        let context = try makeJournal()
        defer { removeDirectory(context.directory) }

        let planID = UUID()
        try context.journal.begin(planID: planID)

        try context.journal.setAction(
            planID: planID,
            actionKind: "keepExistingFilter",
            targetPath: "/tmp/target",
            expectedSHA256: String(repeating: "a", count: 64),
            existingSHA256: String(repeating: "a", count: 64),
            backupPath: nil
        )

        try context.journal.advance(planID: planID, to: .completed)
        try context.journal.advance(planID: planID, to: .recoveryRequired)

        XCTAssertEqual(
            try context.journal.loadSnapshot()?.phase,
            .recoveryRequired
        )
        XCTAssertTrue(try context.journal.hasPendingRecovery())
    }

    func testActionKindConstrainsInitialPhaseTransitions() throws {
        let hash = String(repeating: "a", count: 64)

        // installFilter 不允许进入 backupCreating。
        let install = try makeJournal()
        defer { removeDirectory(install.directory) }

        let installID = UUID()
        try install.journal.begin(planID: installID)
        try install.journal.setAction(
            planID: installID,
            actionKind: "installFilter",
            targetPath: "/tmp/target",
            expectedSHA256: hash,
            existingSHA256: nil,
            backupPath: nil
        )

        XCTAssertThrowsError(
            try install.journal.advance(planID: installID, to: .backupCreating)
        )

        XCTAssertNoThrow(
            try install.journal.advance(planID: installID, to: .installing)
        )

        // replaceFilter 必须先进入 backupCreating。
        let replace = try makeJournal()
        defer { removeDirectory(replace.directory) }

        let replaceID = UUID()
        try replace.journal.begin(planID: replaceID)
        try replace.journal.setAction(
            planID: replaceID,
            actionKind: "replaceFilter",
            targetPath: "/tmp/target",
            expectedSHA256: hash,
            existingSHA256: String(repeating: "b", count: 64),
            backupPath: "/tmp/target.backup.test"
        )

        XCTAssertThrowsError(
            try replace.journal.advance(planID: replaceID, to: .installing)
        )

        XCTAssertNoThrow(
            try replace.journal.advance(planID: replaceID, to: .backupCreating)
        )
    }

    func testKeepExistingCanCompleteDirectlyFromPrepared() throws {
        let context = try makeJournal()
        defer { removeDirectory(context.directory) }

        let planID = UUID()
        let hash = String(repeating: "a", count: 64)

        try context.journal.begin(planID: planID)
        try context.journal.setAction(
            planID: planID,
            actionKind: "keepExistingFilter",
            targetPath: "/tmp/target",
            expectedSHA256: hash,
            existingSHA256: hash,
            backupPath: nil
        )

        try context.journal.advance(planID: planID, to: .completed)

        XCTAssertEqual(
            try context.journal.loadSnapshot()?.phase,
            .completed
        )
    }

}

// MARK: - Journal artifact registration constraints

extension DriverInstallRecoveryAuditorTests {

    private func makePreparedInstallJournal() throws -> (
        journal: DriverInstallTransactionJournal,
        directory: URL,
        planID: UUID,
        targetPath: String
    ) {
        let context = try makeJournal()
        let planID = UUID()
        let targetPath = "/tmp/hp-test-filter"
        let hash = String(repeating: "a", count: 64)

        try context.journal.begin(planID: planID)
        try context.journal.setAction(
            planID: planID,
            actionKind: "installFilter",
            targetPath: targetPath,
            expectedSHA256: hash,
            existingSHA256: nil,
            backupPath: nil
        )

        return (context.journal, context.directory, planID, targetPath)
    }

    private func makeBackupReadyReplaceJournal() throws -> (
        journal: DriverInstallTransactionJournal,
        directory: URL,
        planID: UUID,
        targetPath: String
    ) {
        let context = try makeJournal()
        let planID = UUID()
        let targetPath = "/tmp/hp-test-filter"
        let backupPath = "/tmp/.hp-test-filter.backup.11111111-1111-1111-1111-111111111111"
        let hash = String(repeating: "a", count: 64)
        let oldHash = String(repeating: "b", count: 64)

        try context.journal.begin(planID: planID)
        try context.journal.setAction(
            planID: planID,
            actionKind: "replaceFilter",
            targetPath: targetPath,
            expectedSHA256: hash,
            existingSHA256: oldHash,
            backupPath: backupPath
        )
        try context.journal.advance(planID: planID, to: .backupCreating)
        try context.journal.recordBackup(
            planID: planID,
            path: backupPath,
            sha256: oldHash,
            size: 50
        )

        return (context.journal, context.directory, planID, targetPath)
    }

    private func makeInstalledJournal(
        action: String
    ) throws -> (
        journal: DriverInstallTransactionJournal,
        directory: URL,
        planID: UUID,
        targetPath: String
    ) {
        let context = try makeJournal()
        let planID = UUID()
        let targetPath = "/tmp/hp-test-filter"
        let hash = String(repeating: "a", count: 64)
        let oldHash = String(repeating: "b", count: 64)
        let backupPath = "/tmp/.hp-test-filter.backup.11111111-1111-1111-1111-111111111111"

        try context.journal.begin(planID: planID)
        try context.journal.setAction(
            planID: planID,
            actionKind: action,
            targetPath: targetPath,
            expectedSHA256: hash,
            existingSHA256: action == "replaceFilter" ? oldHash : nil,
            backupPath: action == "replaceFilter" ? backupPath : nil
        )

        let originalMetadata: DriverInstallFileMetadata? =
            action == "replaceFilter"
            ? DriverInstallFileMetadata(
                device: 1,
                inode: 10,
                owner: 0,
                group: 0,
                mode: 0o600,
                size: 50
            )
            : nil

        try context.journal.recordOriginalTarget(
            planID: planID,
            metadata: originalMetadata
        )

        if action == "replaceFilter" {
            try context.journal.advance(planID: planID, to: .backupCreating)
            try context.journal.recordBackup(
                planID: planID,
                path: backupPath,
                sha256: oldHash,
                size: 50
            )
        }

        let installUUID = UUID().uuidString
        try context.journal.setInstallTemporaryPath(
            planID: planID,
            path: "/tmp/.hp-test-filter.install.\(installUUID)"
        )
        try context.journal.advance(planID: planID, to: .installing)
        try context.journal.recordPendingInstall(
            planID: planID,
            sha256: hash,
            size: 100,
            device: 1,
            inode: 2
        )
        try context.journal.recordInstalled(
            planID: planID,
            sha256: hash,
            size: 100,
            device: 1,
            inode: 2
        )

        return (context.journal, context.directory, planID, targetPath)
    }

    func testInstallTemporaryPathAcceptsCanonicalSiblingForInstall() throws {
        let context = try makePreparedInstallJournal()
        defer { removeDirectory(context.directory) }

        let path = "/tmp/.hp-test-filter.install.11111111-1111-1111-1111-111111111111"

        XCTAssertNoThrow(
            try context.journal.setInstallTemporaryPath(
                planID: context.planID,
                path: path
            )
        )

        XCTAssertEqual(
            try context.journal.loadSnapshot()?.installTemporaryPath,
            path
        )
    }

    func testInstallTemporaryPathRejectsInvalidNamesAndWrongPhase() throws {
        let invalidPaths = [
            "/tmp/.other-filter.install.11111111-1111-1111-1111-111111111111",
            "/tmp/.hp-test-filter.restore.11111111-1111-1111-1111-111111111111",
            "/private/tmp/.hp-test-filter.install.11111111-1111-1111-1111-111111111111",
            "/tmp/.hp-test-filter.install.not-a-uuid",
            "/tmp/.hp-test-filter.install.11111111-1111-1111-1111-11111111111Z"
        ]

        for path in invalidPaths {
            let context = try makePreparedInstallJournal()
            defer { removeDirectory(context.directory) }

            XCTAssertThrowsError(
                try context.journal.setInstallTemporaryPath(
                    planID: context.planID,
                    path: path
                ),
                "应拒绝非法临时路径：\(path)"
            )

            XCTAssertNil(try context.journal.loadSnapshot()?.installTemporaryPath)
        }

        let replace = try makeBackupReadyReplaceJournal()
        defer { removeDirectory(replace.directory) }

        let validPath = "/tmp/.hp-test-filter.install.11111111-1111-1111-1111-111111111111"

        XCTAssertNoThrow(
            try replace.journal.setInstallTemporaryPath(
                planID: replace.planID,
                path: validPath
            )
        )
    }

    func testInstallTemporaryPathRejectsKeepExistingAndDuplicateRegistration() throws {
        let context = try makeJournal()
        defer { removeDirectory(context.directory) }

        let planID = UUID()
        let hash = String(repeating: "a", count: 64)

        try context.journal.begin(planID: planID)
        try context.journal.setAction(
            planID: planID,
            actionKind: "keepExistingFilter",
            targetPath: "/tmp/hp-test-filter",
            expectedSHA256: hash,
            existingSHA256: hash,
            backupPath: nil
        )

        XCTAssertThrowsError(
            try context.journal.setInstallTemporaryPath(
                planID: planID,
                path: "/tmp/.hp-test-filter.install.11111111-1111-1111-1111-111111111111"
            )
        )

        XCTAssertNil(try context.journal.loadSnapshot()?.installTemporaryPath)

        let install = try makePreparedInstallJournal()
        defer { removeDirectory(install.directory) }

        let first = "/tmp/.hp-test-filter.install.11111111-1111-1111-1111-111111111111"
        let second = "/tmp/.hp-test-filter.install.22222222-2222-2222-2222-222222222222"

        try install.journal.setInstallTemporaryPath(
            planID: install.planID,
            path: first
        )

        XCTAssertThrowsError(
            try install.journal.setInstallTemporaryPath(
                planID: install.planID,
                path: second
            )
        )

        XCTAssertEqual(
            try install.journal.loadSnapshot()?.installTemporaryPath,
            first
        )
    }

    func testRollbackArtifactsRequireActionSpecificArtifact() throws {
        let install = try makeInstalledJournal(action: "installFilter")
        defer { removeDirectory(install.directory) }

        let quarantine = "/tmp/.hp-test-filter.rollback.11111111-1111-1111-1111-111111111111"

        XCTAssertNoThrow(
            try install.journal.setRollbackArtifacts(
                planID: install.planID,
                quarantinePath: quarantine,
                restoreTemporaryPath: nil
            )
        )

        XCTAssertEqual(
            try install.journal.loadSnapshot()?.rollbackQuarantinePath,
            quarantine
        )
        XCTAssertNil(try install.journal.loadSnapshot()?.restoreTemporaryPath)

        let replace = try makeInstalledJournal(action: "replaceFilter")
        defer { removeDirectory(replace.directory) }

        let restore = "/tmp/.hp-test-filter.restore.22222222-2222-2222-2222-222222222222"

        XCTAssertNoThrow(
            try replace.journal.setRollbackArtifacts(
                planID: replace.planID,
                quarantinePath: nil,
                restoreTemporaryPath: restore
            )
        )

        XCTAssertEqual(
            try replace.journal.loadSnapshot()?.restoreTemporaryPath,
            restore
        )
        XCTAssertNil(try replace.journal.loadSnapshot()?.rollbackQuarantinePath)
    }

    func testRollbackArtifactsRejectWrongTypeInvalidPathAndDuplicate() throws {
        let invalidInstall = try makeInstalledJournal(action: "installFilter")
        defer { removeDirectory(invalidInstall.directory) }

        let restorePath = "/tmp/.hp-test-filter.restore.11111111-1111-1111-1111-111111111111"
        let rollbackPath = "/tmp/.hp-test-filter.rollback.11111111-1111-1111-1111-111111111111"

        XCTAssertThrowsError(
            try invalidInstall.journal.setRollbackArtifacts(
                planID: invalidInstall.planID,
                quarantinePath: nil,
                restoreTemporaryPath: restorePath
            )
        )

        XCTAssertThrowsError(
            try invalidInstall.journal.setRollbackArtifacts(
                planID: invalidInstall.planID,
                quarantinePath: rollbackPath,
                restoreTemporaryPath: restorePath
            )
        )

        XCTAssertThrowsError(
            try invalidInstall.journal.setRollbackArtifacts(
                planID: invalidInstall.planID,
                quarantinePath: "/tmp/.hp-test-filter.rollback.not-a-uuid",
                restoreTemporaryPath: nil
            )
        )

        XCTAssertNil(try invalidInstall.journal.loadSnapshot()?.rollbackQuarantinePath)
        XCTAssertNil(try invalidInstall.journal.loadSnapshot()?.restoreTemporaryPath)

        try invalidInstall.journal.setRollbackArtifacts(
            planID: invalidInstall.planID,
            quarantinePath: rollbackPath,
            restoreTemporaryPath: nil
        )

        XCTAssertThrowsError(
            try invalidInstall.journal.setRollbackArtifacts(
                planID: invalidInstall.planID,
                quarantinePath: "/tmp/.hp-test-filter.rollback.22222222-2222-2222-2222-222222222222",
                restoreTemporaryPath: nil
            )
        )

        XCTAssertEqual(
            try invalidInstall.journal.loadSnapshot()?.rollbackQuarantinePath,
            rollbackPath
        )

        let invalidReplace = try makeInstalledJournal(action: "replaceFilter")
        defer { removeDirectory(invalidReplace.directory) }

        XCTAssertThrowsError(
            try invalidReplace.journal.setRollbackArtifacts(
                planID: invalidReplace.planID,
                quarantinePath: rollbackPath,
                restoreTemporaryPath: nil
            )
        )

        XCTAssertNil(try invalidReplace.journal.loadSnapshot()?.rollbackQuarantinePath)
        XCTAssertNil(try invalidReplace.journal.loadSnapshot()?.restoreTemporaryPath)
    }
}


extension DriverInstallRecoveryAuditorTests {

    func testStartupAuditRunsOnlyOnceAndCachesReport() {
        var invocationCount = 0

        let expected = DriverInstallRecoveryReport(
            generatedAt: Date(),
            status: .noPendingTransaction,
            planID: nil,
            phase: nil,
            targetPath: nil,
            reason: "测试启动审计结果",
            canExecute: false
        )

        let startupAudit = DriverInstallRecoveryStartupAudit {
            invocationCount += 1
            return expected
        }

        let first = startupAudit.runOnce()
        let second = startupAudit.runOnce()

        XCTAssertEqual(invocationCount, 1)
        XCTAssertEqual(first.generatedAt, second.generatedAt)
        XCTAssertEqual(first.status, .noPendingTransaction)
        XCTAssertEqual(second.reason, "测试启动审计结果")
        XCTAssertFalse(first.canExecute)
        XCTAssertFalse(second.canExecute)
        XCTAssertTrue(startupAudit.reportForGate().canExecute)
    }

    func testExecutionGateTranslationAllowsOnlyNoPendingTransaction() {
        let cases: [(DriverInstallRecoveryStatus, Bool)] = [
            (.noPendingTransaction, true),
            (.confirmedCompleted, false),
            (.safeRollback, false),
            (.manualIntervention, false)
        ]

        for (status, expected) in cases {
            let raw = DriverInstallRecoveryReport(
                generatedAt: Date(),
                status: status,
                planID: nil,
                phase: nil,
                targetPath: nil,
                reason: "测试审计状态",
                canExecute: false
            )

            XCTAssertFalse(raw.canExecute)
            let gate = raw.executionGateReport
            XCTAssertEqual(gate.status, status)
            XCTAssertEqual(gate.canExecute, expected, status.rawValue)
        }
    }

    func testGateFailsClosedBeforeStartupAuditCompletes() {
        let startupAudit = DriverInstallRecoveryStartupAudit {
            XCTFail("启动审计尚未执行时，不应调用审计操作")
            return DriverInstallRecoveryReport(
                generatedAt: Date(),
                status: .noPendingTransaction,
                planID: nil,
                phase: nil,
                targetPath: nil,
                reason: "不应出现",
                canExecute: false
            )
        }

        let report = startupAudit.reportForGate()

        XCTAssertEqual(report.status, .manualIntervention)
        XCTAssertFalse(report.canExecute)
        XCTAssertTrue(report.reason.contains("尚未完成"))
    }
}


// MARK: - Restart recovery audit tests

extension DriverInstallRecoveryAuditorTests {

    func testRestartAuditBackupCreatingRequiresManualIntervention() throws {
        let context = try makeJournal()
        defer { removeDirectory(context.directory) }

        let planID = UUID()
        let targetPath = "/tmp/hp-test-filter"
        let backupPath = "/tmp/.hp-test-filter.backup.\(UUID().uuidString)"

        try context.journal.begin(planID: planID)
        try context.journal.setAction(
            planID: planID,
            actionKind: "replaceFilter",
            targetPath: targetPath,
            expectedSHA256: expectedHash,
            existingSHA256: oldHash,
            backupPath: backupPath
        )
        try context.journal.advance(planID: planID, to: .backupCreating)

        // 创建新 Journal 实例，读取已持久化的事务记录。
        let restartedJournal = DriverInstallTransactionJournal(
            directoryPath: context.directory.path,
            expectedOwner: getuid(),
            expectedGroup: getgid()
        )

        let originalTarget = evidence(
            hash: oldHash,
            size: 50,
            device: 1,
            inode: 10
        )

        let report = DriverInstallRecoveryAuditor.audit(
            journal: restartedJournal,
            expectedTarget: targetPath,
            evidenceProvider: { path in
                path == targetPath ? originalTarget : nil
            }
        )

        XCTAssertEqual(report.status, .manualIntervention)
        XCTAssertFalse(report.canExecute)

        let snapshot = try restartedJournal.loadSnapshot()
        XCTAssertEqual(snapshot?.planID, planID)
        XCTAssertEqual(snapshot?.phase, .backupCreating)
    }

    func testRestartAuditInstallingRequiresManualIntervention() throws {
        let context = try makePreparedInstallJournal()
        defer { removeDirectory(context.directory) }

        let temporaryPath =
            "/tmp/.hp-test-filter.install.\(UUID().uuidString)"

        try context.journal.setInstallTemporaryPath(
            planID: context.planID,
            path: temporaryPath
        )
        try context.journal.advance(
            planID: context.planID,
            to: .installing
        )

        let restartedJournal = DriverInstallTransactionJournal(
            directoryPath: context.directory.path,
            expectedOwner: getuid(),
            expectedGroup: getgid()
        )

        let report = DriverInstallRecoveryAuditor.audit(
            journal: restartedJournal,
            expectedTarget: context.targetPath,
            evidenceProvider: { _ in nil }
        )

        XCTAssertEqual(report.status, .manualIntervention)
        XCTAssertFalse(report.canExecute)

        let snapshot = try restartedJournal.loadSnapshot()
        XCTAssertEqual(snapshot?.phase, .installing)
        XCTAssertEqual(snapshot?.installTemporaryPath, temporaryPath)
    }

    func testRestartAuditRollbackStartedRequiresManualIntervention() throws {
        let context = try makeInstalledJournal(action: "installFilter")
        defer { removeDirectory(context.directory) }

        let quarantinePath =
            "/tmp/.hp-test-filter.rollback.\(UUID().uuidString)"

        try context.journal.setRollbackArtifacts(
            planID: context.planID,
            quarantinePath: quarantinePath,
            restoreTemporaryPath: nil
        )
        try context.journal.advance(
            planID: context.planID,
            to: .rollbackStarted
        )

        let restartedJournal = DriverInstallTransactionJournal(
            directoryPath: context.directory.path,
            expectedOwner: getuid(),
            expectedGroup: getgid()
        )

        let installedTarget = evidence(
            hash: expectedHash,
            size: 100,
            device: 1,
            inode: 2
        )

        let report = DriverInstallRecoveryAuditor.audit(
            journal: restartedJournal,
            expectedTarget: context.targetPath,
            evidenceProvider: { path in
                path == context.targetPath ? installedTarget : nil
            }
        )

        XCTAssertEqual(report.status, .manualIntervention)
        XCTAssertFalse(report.canExecute)

        let snapshot = try restartedJournal.loadSnapshot()
        XCTAssertEqual(snapshot?.phase, .rollbackStarted)
        XCTAssertEqual(snapshot?.rollbackQuarantinePath, quarantinePath)
    }

    func testRestartAuditCompletedJournalRemainsConfirmedAndReadOnly() throws {
        let context = try makeInstalledJournal(action: "installFilter")
        defer { removeDirectory(context.directory) }

        try context.journal.advance(
            planID: context.planID,
            to: .completed
        )

        let restartedJournal = DriverInstallTransactionJournal(
            directoryPath: context.directory.path,
            expectedOwner: getuid(),
            expectedGroup: getgid()
        )

        let installedTarget = evidence(
            hash: expectedHash,
            size: 100,
            device: 1,
            inode: 2
        )

        let report = DriverInstallRecoveryAuditor.audit(
            journal: restartedJournal,
            expectedTarget: context.targetPath,
            evidenceProvider: { path in
                path == context.targetPath ? installedTarget : nil
            }
        )

        XCTAssertEqual(report.status, .confirmedCompleted)
        XCTAssertFalse(report.canExecute)

        // 审计只读，不自动清除 completed Journal。
        let snapshot = try restartedJournal.loadSnapshot()
        XCTAssertEqual(snapshot?.planID, context.planID)
        XCTAssertEqual(snapshot?.phase, .completed)
    }
}


extension DriverInstallRecoveryAuditorTests {

    func testFailedInstallWithCompleteNoCommitEvidenceIsSafeToAbandon() {
        let record = makeSnapshot(
            phase: .failed,
            schemaVersion: 5,
            originalTargetExists: false,
            installed: false
        )

        let result = DriverInstallRecoveryAuditor.auditFailedRecord(
            record: record,
            target: nil,
            backup: nil,
            installTemporary: nil,
            quarantine: nil,
            restoreTemporary: nil
        )

        XCTAssertEqual(result.status, .safeRollback)
        XCTAssertFalse(result.canExecute)
    }

    func testFailedInstallRejectsUnexpectedTarget() {
        let record = makeSnapshot(
            phase: .failed,
            schemaVersion: 5,
            originalTargetExists: false,
            installed: false
        )

        let result = DriverInstallRecoveryAuditor.auditFailedRecord(
            record: record,
            target: evidence(hash: expectedHash),
            backup: nil,
            installTemporary: nil,
            quarantine: nil,
            restoreTemporary: nil
        )

        XCTAssertEqual(result.status, .manualIntervention)
    }

    func testFailedInstallRejectsResidualTemporaryArtifact() {
        let record = makeSnapshot(
            phase: .failed,
            schemaVersion: 5,
            originalTargetExists: false,
            installed: false
        )

        let result = DriverInstallRecoveryAuditor.auditFailedRecord(
            record: record,
            target: nil,
            backup: nil,
            installTemporary: evidence(hash: expectedHash),
            quarantine: nil,
            restoreTemporary: nil
        )

        XCTAssertEqual(result.status, .manualIntervention)
    }

    func testFailedInstallRejectsPersistedInstalledIdentity() {
        let record = makeSnapshot(
            phase: .failed,
            schemaVersion: 5,
            originalTargetExists: false
        )

        let result = DriverInstallRecoveryAuditor.auditFailedRecord(
            record: record,
            target: nil,
            backup: nil,
            installTemporary: nil,
            quarantine: nil,
            restoreTemporary: nil
        )

        XCTAssertEqual(result.status, .manualIntervention)
    }

    func testFailedReplaceAlwaysRequiresManualIntervention() {
        let record = makeSnapshot(
            phase: .failed,
            action: "replaceFilter",
            backup: true,
            schemaVersion: 5,
            installed: false
        )

        let result = DriverInstallRecoveryAuditor.auditFailedRecord(
            record: record,
            target: evidence(hash: oldHash, size: 50),
            backup: nil,
            installTemporary: nil,
            quarantine: nil,
            restoreTemporary: nil
        )

        XCTAssertEqual(result.status, .manualIntervention)
    }
}


// MARK: - Recovery terminal state

extension DriverInstallRecoveryAuditorTests {

    func testFinishRecoveryAtomicallyMarksRolledBackAndClearsRecoveryState() throws {
        let context = try makeInstalledJournal(action: "replaceFilter")
        defer { removeDirectory(context.directory) }

        let restorePath =
            "/tmp/.hp-test-filter.restore.\(UUID().uuidString)"

        try context.journal.setRollbackArtifacts(
            planID: context.planID,
            quarantinePath: nil,
            restoreTemporaryPath: restorePath
        )

        try context.journal.beginRecovery(
            planID: context.planID,
            operation: .restoreOriginalFromBackup
        )

        try context.journal.recordRecoveryTemporary(
            planID: context.planID,
            sha256: String(repeating: "b", count: 64),
            size: 50,
            device: 1,
            inode: 3
        )

        try context.journal.advanceRecoveryStage(
            planID: context.planID,
            to: .temporaryReady
        )
        try context.journal.advanceRecoveryStage(
            planID: context.planID,
            to: .targetMutated
        )
        try context.journal.advanceRecoveryStage(
            planID: context.planID,
            to: .cleanupComplete
        )

        try context.journal.finishRecovery(planID: context.planID)

        let snapshot = try XCTUnwrap(
            context.journal.loadSnapshot()
        )

        XCTAssertEqual(snapshot.phase, .rolledBack)
        XCTAssertNil(snapshot.recoveryOperation)
        XCTAssertNil(snapshot.recoveryStage)
        XCTAssertNil(snapshot.recoveryTemporarySHA256)
        XCTAssertNil(snapshot.recoveryTemporarySize)
        XCTAssertNil(snapshot.recoveryTemporaryDevice)
        XCTAssertNil(snapshot.recoveryTemporaryInode)

        // 终态记录允许清除。
        XCTAssertNoThrow(
            try context.journal.clear(planID: context.planID)
        )
        XCTAssertNil(try context.journal.loadSnapshot())
    }
}
