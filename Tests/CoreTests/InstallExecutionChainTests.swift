import XCTest
import Foundation
import Darwin

/// 模块 8 安装执行链测试：全部使用 mock，不触碰真实 CUPS 队列、
/// 不安装或修改系统过滤器，也不执行任何真实打印操作。
final class InstallExecutionChainTests: XCTestCase {

    func testKeepsFilterAndCreatesMissingQueue() throws {
        try exerciseKeptFilterQueue(.success)
    }

    func testUnconfirmedQueueCreationPreservesJournalForReview() throws {
        try exerciseKeptFilterQueue(.unconfirmed)
    }

    func testFailedCreationWithConfirmedAbsenceClearsQueueRecoveryMarker() throws {
        try exerciseKeptFilterQueue(.confirmedAbsent)
    }

    func testFailedCreationWithQueueStillPresentPreservesJournalForReview() throws {
        try exerciseKeptFilterQueue(.presentAfterFailure)
    }

    func testFailedVerificationPreservesJournalForReview() throws {
        try exerciseKeptFilterQueue(.verificationFailed)
    }

    func testFailedOwnershipWritePreservesVerifiedQueueEvidence() throws {
        try exerciseKeptFilterQueue(.ownershipWriteFailed)
    }

    private enum QueueOutcome {
        case success
        case unconfirmed
        case confirmedAbsent
        case presentAfterFailure
        case verificationFailed
        case ownershipWriteFailed
    }

    private func exerciseKeptFilterQueue(_ outcome: QueueOutcome) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = DriverInstallTransactionJournal(
            directoryPath: directory.path, expectedOwner: getuid(), expectedGroup: getgid()
        )
        let registry = InstallPlanRegistry()
        let snapshot = makeSnapshot()
        let hash = DriverResourceIntegrity.expectedFilterSHA256
        let queue = InstallQueueConfiguration(
            queueName: snapshot.queueName, deviceURI: snapshot.deviceURI,
            displayName: snapshot.displayName, ppdSourcePath: "/fixture.ppd",
            ppdSHA256: DriverResourceIntegrity.expectedPPDSHA256,
            cupsFilterPath: DriverResourceIntegrity.expectedFilterInstallPath
        )
        let plan = makePlan(configuration: snapshot, actions: [
            InstallAction(
                id: "keep", kind: .keepExistingFilter, title: "", details: "",
                targetPath: queue.cupsFilterPath, expectedSHA256: hash,
                existingSHA256: hash, requiresBackup: false
            ),
            InstallAction(
                id: "create", kind: .createQueue, title: "", details: "",
                targetPath: nil, expectedSHA256: nil, existingSHA256: nil,
                requiresBackup: false, queueConfiguration: queue
            )
        ])
        try registry.store(plan)
        var created = false
        var verified = false
        var creationAttempted = false
        var persistedOwnership = false
        let coordinator = DriverInstallTransactionCoordinator(
            registry: registry,
            executor: makeExecutor(registry: registry, counters: ExecutorCallCounters()),
            recoveryReportProvider: { self.makeGateReport(canExecute: true) },
            queueRunner: { path, arguments in
                if path == CUPSQueueConfigurator.lpadminPath {
                    XCTAssertFalse(creationAttempted)
                    XCTAssertEqual(arguments.first, "-p")
                    XCTAssertEqual(try journal.loadSnapshot()?.queueCreation?.queueName, queue.queueName)
                    creationAttempted = true
                    created = outcome != .confirmedAbsent
                    if outcome == .confirmedAbsent || outcome == .presentAfterFailure {
                        return CUPSCommandResult(exitCode: 1, stdout: "", stderr: "creation failed")
                    }
                    return CUPSCommandResult(exitCode: 0, stdout: "", stderr: "")
                }
                if !created {
                    return CUPSCommandResult(exitCode: 1, stdout: "", stderr: "unknown printer \(queue.queueName)")
                }
                if arguments.first == "-v" {
                    let readbackSucceeds = outcome != .unconfirmed
                    return CUPSCommandResult(
                        exitCode: readbackSucceeds ? 0 : 1,
                        stdout: readbackSucceeds ? "device for printer: \(queue.deviceURI)" : "",
                        stderr: ""
                    )
                }
                return CUPSCommandResult(exitCode: 0, stdout: "printer is idle", stderr: "")
            },
            journal: journal,
            verifyKeptFilter: { _, _ in },
            verifyCreatedQueue: { _ in
                verified = true
                if outcome == .verificationFailed {
                    throw CUPSQueueConfiguratorError.installedPPDMismatch
                }
            },
            validateQueue: { queue in
                ValidatedQueueParameters(
                    queueName: queue.queueName, deviceURI: queue.deviceURI,
                    ppdPath: try XCTUnwrap(queue.ppdSourcePath), displayName: queue.displayName
                )
            },
            captureQueueOwnership: { queue, uuid in
                ManagedQueueRecord(printerUUID: uuid, ppdDevice: 1, ppdInode: 2,
                                   ppdHash: DriverResourceIntegrity.expectedPPDSHA256, deviceURI: queue.deviceURI)
            },
            persistQueueOwnership: { ownership, _ in
                XCTAssertTrue(verified)
                XCTAssertEqual(try journal.loadSnapshot()?.createdQueueOwnership?.ppdInode, ownership.ppdInode)
                if outcome == .ownershipWriteFailed { throw CocoaError(.fileWriteNoPermission) }
                persistedOwnership = true
            }
        )

        switch outcome {
        case .success:
            let result = try coordinator.execute(planID: plan.id, configuration: snapshot)
            XCTAssertEqual(result.status, .succeeded)
            XCTAssertTrue(verified)
            XCTAssertTrue(persistedOwnership)
            XCTAssertNil(try journal.loadSnapshot())
        case .confirmedAbsent:
            XCTAssertThrowsError(try coordinator.execute(planID: plan.id, configuration: snapshot)) { error in
                guard case CUPSQueueConfiguratorError.creationFailed = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            let record = try XCTUnwrap(journal.loadSnapshot())
            XCTAssertEqual(record.phase, .failed)
            XCTAssertNil(record.queueCreation)
            XCTAssertFalse(verified)
            XCTAssertFalse(created)
        case .unconfirmed, .presentAfterFailure, .verificationFailed, .ownershipWriteFailed:
            XCTAssertThrowsError(try coordinator.execute(planID: plan.id, configuration: snapshot)) { error in
                guard case DriverInstallTransactionError.queueOutcomeRequiresReview = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            XCTAssertEqual(verified, outcome == .verificationFailed || outcome == .ownershipWriteFailed)
            let record = try XCTUnwrap(journal.loadSnapshot())
            XCTAssertFalse(persistedOwnership)
            XCTAssertEqual(record.createdQueueOwnership?.ppdInode, outcome == .ownershipWriteFailed ? 2 : nil)
            XCTAssertEqual(record.phase, .recoveryRequired)
            XCTAssertEqual(record.queueCreation?.queueName, queue.queueName)
            let audit = DriverInstallRecoveryAuditor.audit(
                journal: journal, expectedTarget: DriverResourceIntegrity.expectedFilterInstallPath,
                evidenceProvider: { _ in XCTFail("Queue review must precede filter recovery"); return nil }
            )
            XCTAssertEqual(audit.status, .manualIntervention)
        }
        XCTAssertTrue(creationAttempted)
    }

    // MARK: - Test doubles

    private final class ExecutorCallCounters {
        var resourceProviderCalls = 0
        var fileValidatorCalls = 0
        var hashProviderCalls = 0
        var targetVerifierCalls = 0

        var allZero: Bool {
            resourceProviderCalls == 0
                && fileValidatorCalls == 0
                && hashProviderCalls == 0
                && targetVerifierCalls == 0
        }
    }

    private func makeSnapshot(
        id: UUID = UUID(),
        displayName: String = "HP Laser 102w",
        queueName: String = "HP_Laser_102w",
        hostName: String = "printer.local",
        port: Int = 631,
        updatedAt: Date = Date()
    ) -> InstallConfigurationSnapshot {
        let configuration = PrinterConfiguration(
            id: id,
            displayName: displayName,
            queueName: queueName,
            endpoint: ManualPrinterEndpoint(
                hostName: hostName,
                port: port,
                resourcePath: "/ipp/print",
                isSecure: false
            ),
            createdAt: Date(),
            updatedAt: updatedAt
        )
        return InstallConfigurationSnapshot(configuration: configuration)
    }

    private func makeFilterAction() -> InstallAction {
        InstallAction(
            id: "filter-action",
            kind: .installFilter,
            title: "安装过滤器",
            details: "测试用过滤器动作",
            targetPath: DriverResourceIntegrity.expectedFilterInstallPath,
            expectedSHA256: DriverResourceIntegrity.expectedFilterSHA256,
            existingSHA256: nil,
            requiresBackup: false
        )
    }

    private func makePlan(
        id: UUID = UUID(),
        expiresAt: Date = Date().addingTimeInterval(60),
        configuration: InstallConfigurationSnapshot? = nil,
        actions: [InstallAction] = []
    ) -> InstallPlan {
        InstallPlan(
            id: id,
            driverID: DriverResourceIntegrity.expectedDriverID,
            driverName: "HP Laser 102w",
            createdAt: Date(),
            expiresAt: expiresAt,
            riskLevel: .low,
            summary: "模块 8 执行链测试",
            actions: actions,
            printerConfiguration: configuration
        )
    }

    private func makeExecutor(
        registry: InstallPlanRegistry,
        counters: ExecutorCallCounters
    ) -> DriverInstallExecutor {
        DriverInstallExecutor(
            registry: registry,
            resourceRootProvider: {
                counters.resourceProviderCalls += 1
                return URL(fileURLWithPath: "/tmp/hp-102w-mock-resource-root")
            },
            fileValidator: { _ in
                counters.fileValidatorCalls += 1
                return true
            },
            hashProvider: { _ in
                counters.hashProviderCalls += 1
                return DriverResourceIntegrity.expectedFilterSHA256
            },
            targetStateVerifier: { _ in
                counters.targetVerifierCalls += 1
            }
        )
    }

    private func makeGateReport(canExecute: Bool) -> DriverInstallRecoveryReport {
        DriverInstallRecoveryReport(
            generatedAt: Date(),
            status: .noPendingTransaction,
            planID: nil,
            phase: nil,
            targetPath: nil,
            reason: canExecute ? "测试门禁放行" : "测试门禁阻断",
            canExecute: canExecute
        )
    }

    // MARK: - 1. 配置匹配放行

    func testMatchingConfigurationAllowsClaim() throws {
        let registry = InstallPlanRegistry()
        let snapshot = makeSnapshot()
        let plan = makePlan(
            configuration: snapshot,
            actions: [makeFilterAction()]
        )
        try registry.store(plan)

        let counters = ExecutorCallCounters()
        let executor = makeExecutor(registry: registry, counters: counters)

        let context = try executor.claimAndValidate(
            planID: plan.id,
            configuration: snapshot
        )

        XCTAssertEqual(context.plan.id, plan.id)
        XCTAssertEqual(registry.status(for: plan.id), .executing)
        XCTAssertEqual(counters.targetVerifierCalls, 1, "matches 通过后应进入目标状态校验")
    }

    // MARK: - 2. 配置变化即停 + 干净释放

    func testConfigurationChangeStopsAndReleasesPlanAsFailed() throws {
        let changedSnapshots = [
            makeSnapshot(displayName: "改名后的打印机"),
            makeSnapshot(queueName: "Changed_Queue"),
            makeSnapshot(hostName: "other-printer.local")
        ]

        for (index, changed) in changedSnapshots.enumerated() {
            let registry = InstallPlanRegistry()
            let original = makeSnapshot()
            let plan = makePlan(
                configuration: original,
                actions: [makeFilterAction()]
            )
            try registry.store(plan)

            let counters = ExecutorCallCounters()
            let executor = makeExecutor(registry: registry, counters: counters)

            XCTAssertThrowsError(
                try executor.claimAndValidate(
                    planID: plan.id,
                    configuration: changed
                )
            ) { error in
                guard case DriverInstallExecutorError.configurationChanged = error else {
                    return XCTFail(
                        "变体 \(index)：预期 configurationChanged，实际为 \(error)"
                    )
                }
            }

            XCTAssertEqual(registry.status(for: plan.id), .failed)
            XCTAssertNotEqual(registry.status(for: plan.id), .executing)
            XCTAssertTrue(
                counters.allZero,
                "配置失配后不得调用任何资源校验、文件校验或目标状态校验"
            )
        }
    }

    // MARK: - 3. 过期不能执行

    func testExpiredPlanCannotBeClaimed() throws {
        let registry = InstallPlanRegistry()
        let snapshot = makeSnapshot()
        let plan = makePlan(
            expiresAt: Date().addingTimeInterval(-1),
            configuration: snapshot,
            actions: [makeFilterAction()]
        )

        XCTAssertThrowsError(try registry.store(plan)) { error in
            guard case InstallPlanRegistryError.expired = error else {
                return XCTFail("预期 expired，实际为 \(error)")
            }
        }

        let counters = ExecutorCallCounters()
        let executor = makeExecutor(registry: registry, counters: counters)

        XCTAssertThrowsError(
            try executor.claimAndValidate(
                planID: plan.id,
                configuration: snapshot
            )
        ) { error in
            guard case InstallPlanRegistryError.notFound = error else {
                return XCTFail("预期 notFound，实际为 \(error)")
            }
        }

        XCTAssertTrue(counters.allZero, "过期计划不得进入任何校验")
    }

    // MARK: - 4. 重复执行不能跑

    func testSecondClaimIsBlockedBeforeConsumedState() throws {
        let registry = InstallPlanRegistry()
        let snapshot = makeSnapshot()
        let plan = makePlan(
            configuration: snapshot,
            actions: [makeFilterAction()]
        )
        try registry.store(plan)

        let counters = ExecutorCallCounters()
        let executor = makeExecutor(registry: registry, counters: counters)

        _ = try executor.claimAndValidate(
            planID: plan.id,
            configuration: snapshot
        )
        XCTAssertEqual(registry.status(for: plan.id), .executing)

        XCTAssertThrowsError(
            try executor.claimAndValidate(
                planID: plan.id,
                configuration: snapshot
            )
        ) { error in
            guard case InstallPlanRegistryError.alreadyExecuting = error else {
                return XCTFail("预期 alreadyExecuting，实际为 \(error)")
            }
        }

        try registry.finishExecution(for: plan.id, with: .succeeded)

        XCTAssertThrowsError(
            try executor.claimAndValidate(
                planID: plan.id,
                configuration: snapshot
            )
        ) { error in
            guard case InstallPlanRegistryError.alreadyConsumed = error else {
                return XCTFail("预期 alreadyConsumed，实际为 \(error)")
            }
        }
    }

    // MARK: - 5. 门禁阻断优先

    func testGateBlocksBeforeClaimConfigurationCheckAndQueueRunner() throws {
        let registry = InstallPlanRegistry()
        let snapshot = makeSnapshot()
        let plan = makePlan(
            configuration: snapshot,
            actions: [makeFilterAction()]
        )
        try registry.store(plan)

        let counters = ExecutorCallCounters()
        let executor = makeExecutor(registry: registry, counters: counters)

        var gateCalls = 0
        var queueRunnerCalls = 0
        let queueRunner: CUPSCommandRunner = { _, _ in
            queueRunnerCalls += 1
            return CUPSCommandResult(exitCode: 0, stdout: "", stderr: "")
        }

        let coordinator = DriverInstallTransactionCoordinator(
            registry: registry,
            executor: executor,
            recoveryReportProvider: {
                gateCalls += 1
                return self.makeGateReport(canExecute: false)
            },
            queueRunner: queueRunner
        )

        XCTAssertThrowsError(
            try coordinator.execute(
                planID: plan.id,
                configuration: snapshot
            )
        ) { error in
            guard case DriverInstallTransactionError.recoveryProtectionIncomplete = error else {
                return XCTFail("预期 recoveryProtectionIncomplete，实际为 \(error)")
            }
        }

        XCTAssertEqual(gateCalls, 1)
        XCTAssertTrue(counters.allZero, "门禁阻断后不得领取计划或做配置/文件校验")
        XCTAssertEqual(queueRunnerCalls, 0, "门禁阻断后不得调用 CUPS 命令执行器")
        XCTAssertEqual(registry.status(for: plan.id), .pending)
    }

    func testUpgradeEnvironmentChangeStopsBeforeQueueCommandsAndJournal() throws {
        let registry = InstallPlanRegistry()
        let configuration = makeSnapshot()
        let queue = InstallQueueConfiguration(
            queueName: configuration.queueName, deviceURI: configuration.deviceURI,
            displayName: configuration.displayName, ppdSourcePath: nil,
            ppdSHA256: nil, cupsFilterPath: nil
        )
        let plan = makePlan(configuration: configuration, actions: [
            InstallAction(
                id: "replace", kind: .replaceFilter, title: "", details: "",
                targetPath: DriverResourceIntegrity.expectedFilterInstallPath,
                expectedSHA256: DriverResourceIntegrity.expectedFilterSHA256,
                existingSHA256: String(repeating: "a", count: 64), requiresBackup: true
            ),
            InstallAction(
                id: "preserve", kind: .preserveExistingQueue, title: "", details: "",
                targetPath: nil, expectedSHA256: nil, existingSHA256: nil,
                requiresBackup: false, queueConfiguration: queue
            )
        ])
        try registry.store(plan)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = DriverInstallTransactionJournal(
            directoryPath: directory.path, expectedOwner: getuid(), expectedGroup: getgid()
        )
        let coordinator = DriverInstallTransactionCoordinator(
            registry: registry,
            executor: makeExecutor(registry: registry, counters: ExecutorCallCounters()),
            recoveryReportProvider: { self.makeGateReport(canExecute: true) },
            queueRunner: { _, _ in
                XCTFail("CUPS must not run after rejection")
                throw DriverInstallTransactionError.invalidTarget
            },
            journal: journal,
            verifyUpgradeEnvironment: { claimedPlan, snapshot in
                XCTAssertEqual(claimedPlan.id, plan.id)
                XCTAssertEqual(snapshot, configuration)
                throw DriverInstallTransactionError.targetStateDoesNotMatchPlan
            }
        )
        XCTAssertThrowsError(try coordinator.execute(planID: plan.id, configuration: configuration)) { error in
            guard case DriverInstallTransactionError.targetStateDoesNotMatchPlan = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertNil(try journal.loadSnapshot())
        XCTAssertEqual(registry.status(for: plan.id), .failed)
    }

}
