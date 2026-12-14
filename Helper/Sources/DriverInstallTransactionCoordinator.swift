import Foundation

enum DriverInstallTransactionError: Error {
    case unsupportedAction
    case invalidTarget
    case targetStateDoesNotMatchPlan
    case statusUpdateFailed
    // Registry 已登记终态，仅 Journal 清理失败；不得再回滚或修改终态。
    case journalCleanupFailed
    case recoveryProtectionIncomplete
    case queueOutcomeRequiresReview
    case replacementVerificationFailed
}

struct DriverInstallTransactionResult: Equatable {
    let planID: UUID
    let status: InstallPlanExecutionStatus
    let backupPath: String?
    let installed: DriverInstallAtomicResult?
}

final class DriverInstallTransactionCoordinator {
    private let registry: InstallPlanRegistry
    private let executor: DriverInstallExecutor
    private let requireRootOwnership: Bool
    private let recoveryReportProvider: () -> DriverInstallRecoveryReport
    private let queueRunner: CUPSCommandRunner
    private let journal: DriverInstallTransactionJournal
    private let verifyKeptFilter: (String, Bool) throws -> Void
    private let verifyCreatedQueue: (ValidatedQueueParameters) throws -> Void
    private let validateQueue: (InstallQueueConfiguration) throws -> ValidatedQueueParameters
    private let captureQueueOwnership: (InstallQueueConfiguration, UUID?) throws -> ManagedQueueRecord
    private let persistQueueOwnership: (ManagedQueueRecord, InstallQueueConfiguration) throws -> Void
    private let verifyUpgradeEnvironment: (InstallPlan, InstallConfigurationSnapshot?) throws -> Void

    init(
        registry: InstallPlanRegistry = .shared,
        executor: DriverInstallExecutor? = nil,
        requireRootOwnership: Bool = true,
        recoveryReportProvider: @escaping () -> DriverInstallRecoveryReport = {
            DriverInstallRecoveryStartupAudit.shared.reportForGate()
        },
        queueRunner: CUPSCommandRunner? = nil,
        journal: DriverInstallTransactionJournal = .shared,
        verifyKeptFilter: @escaping (String, Bool) throws -> Void = { hash, requireRoot in
            _ = try DriverInstallAtomicInstaller.verifyExistingTarget(
                expectedSHA256: hash, requireRootOwnership: requireRoot
            )
        },
        verifyCreatedQueue: @escaping (ValidatedQueueParameters) throws -> Void = {
            try CUPSQueueConfigurator.verifyInstalledPPD($0)
        },
        validateQueue: @escaping (InstallQueueConfiguration) throws -> ValidatedQueueParameters = {
            try CUPSQueueConfigurator.validate(configuration: $0)
        },
        captureQueueOwnership: @escaping (InstallQueueConfiguration, UUID?) throws -> ManagedQueueRecord = ManagedQueueRecord.captureOwnership,
        persistQueueOwnership: @escaping (ManagedQueueRecord, InstallQueueConfiguration) throws -> Void = { ownership, queue in
            try ownership.persistVerifiedOwnership(for: queue)
        },
        verifyUpgradeEnvironment: @escaping (InstallPlan, InstallConfigurationSnapshot?) throws -> Void = { _, _ in
            throw DriverInstallTransactionError.targetStateDoesNotMatchPlan
        }
    ) {
        self.registry = registry
        self.executor = executor ?? DriverInstallExecutor(registry: registry)
        self.requireRootOwnership = requireRootOwnership
        self.recoveryReportProvider = recoveryReportProvider
        self.queueRunner = queueRunner ?? CUPSQueueConfigurator.processRunner()
        self.journal = journal
        self.verifyKeptFilter = verifyKeptFilter
        self.verifyCreatedQueue = verifyCreatedQueue
        self.validateQueue = validateQueue
        self.captureQueueOwnership = captureQueueOwnership
        self.persistQueueOwnership = persistQueueOwnership
        self.verifyUpgradeEnvironment = verifyUpgradeEnvironment
    }

    /// 执行已登记的安装计划；队列配置只在恢复门禁通过后才可能执行。
    /// configuration 为固定 CLI 参数构造的当前配置快照，默认 nil 仅为兼容既有调用者。
    func execute(
        planID: UUID,
        configuration: InstallConfigurationSnapshot? = nil
    ) throws -> DriverInstallTransactionResult {
        // 必须在领取计划、创建 Journal 或进行任何文件操作前检查恢复门禁。
        guard recoveryReportProvider().canExecute else {
            throw DriverInstallTransactionError.recoveryProtectionIncomplete
        }

        // 领取并验证计划。此阶段不修改系统文件。
        let context = try executor.claimAndValidate(
            planID: planID,
            configuration: configuration
        )
        let plan = context.plan
        let journal = self.journal
        do {
            if plan.upgradesFilterForExistingQueue {
                try verifyUpgradeEnvironment(plan, configuration)
            }
            try CUPSQueueConfigurator.verifyPlannedQueues(plan.actions, runner: queueRunner)
        } catch {
            try? finish(planID, .failed)
            throw error
        }

        do {
            try journal.begin(planID: planID)
        } catch {
            try? finish(planID, .failed)
            throw error
        }

        guard let action = plan.actions.first(where: {
            $0.kind == .installFilter ||
            $0.kind == .replaceFilter ||
            $0.kind == .keepExistingFilter
        }) else {
            try finishAndClear(journal, planID, .failed)
            throw DriverInstallTransactionError.unsupportedAction
        }

        guard let targetPath = action.targetPath,
              targetPath == DriverResourceIntegrity.expectedFilterInstallPath,
              let expectedHash = action.expectedSHA256,
              expectedHash == DriverResourceIntegrity.expectedFilterSHA256 else {
            try finishAndClear(journal, planID, .failed)
            throw DriverInstallTransactionError.invalidTarget
        }

        let plannedBackupName: String? =
            action.kind == .replaceFilter
            ? ".\((targetPath as NSString).lastPathComponent).backup.\(UUID().uuidString)"
            : nil

        let plannedBackupPath = plannedBackupName.map {
            (targetPath as NSString).deletingLastPathComponent + "/" + $0
        }

        do {
            try journal.setAction(
                planID: planID,
                actionKind: action.kind.rawValue,
                targetPath: targetPath,
                expectedSHA256: expectedHash,
                existingSHA256: action.existingSHA256,
                backupPath: plannedBackupPath
            )
        } catch {
            preserveForRecovery(journal, planID)
            throw error
        }

        // 保留现有 Filter：只重新验证，不修改系统文件。
        if action.kind == .keepExistingFilter {
            do {
                guard action.existingSHA256 == expectedHash,
                      !action.requiresBackup else {
                    throw DriverInstallTransactionError.invalidTarget
                }

                try verifyKeptFilter(expectedHash, requireRootOwnership)
                try configureQueueIfNeeded(plan: plan)
            } catch DriverInstallTransactionError.queueOutcomeRequiresReview {
                preserveForRecovery(journal, planID)
                throw DriverInstallTransactionError.queueOutcomeRequiresReview
            } catch {
                try finishAndClear(journal, planID, .failed)
                throw error
            }

            // 成功收尾独立于验证 catch，避免清理失败后再次提交 .failed。
            do {
                try finishAndClear(journal, planID, .succeeded)
            } catch {
                // 仅清理失败时 Registry 已是 succeeded，必须保留 completed。
                if let transactionError = error as? DriverInstallTransactionError,
                   case .journalCleanupFailed = transactionError {
                    throw error
                }

                // Registry 终态提交失败时，仍处于 executing，转入恢复状态。
                preserveForRecovery(journal, planID)
                throw error
            }

            return DriverInstallTransactionResult(
                planID: planID,
                status: .succeeded,
                backupPath: nil,
                installed: nil
            )
        }

        let targetState: DriverInstallTargetState

        do {
            if action.kind == .installFilter {
                try DriverInstallAtomicInstaller.verifyTargetAbsent(
                    at: targetPath, prepareDirectories: true,
                    requireRootOwnership: requireRootOwnership
                )
            }
            targetState = try DriverInstallFileSystem.inspect(
                path: targetPath,
                requireRootOwnership: requireRootOwnership
            )
        } catch {
            try finishAndClear(journal, planID, .failed)
            throw error
        }

        let backup: DriverInstallBackupResult?

        switch action.kind {
        case .installFilter:
            guard case .missing = targetState,
                  action.existingSHA256 == nil,
                  !action.requiresBackup else {
                try finishAndClear(journal, planID, .failed)
                throw DriverInstallTransactionError.targetStateDoesNotMatchPlan
            }
            do {
                try journal.recordOriginalTarget(
                    planID: planID,
                    metadata: nil
                )
            } catch {
                preserveForRecovery(journal, planID)
                throw error
            }

            backup = nil

        case .replaceFilter:
            guard case .existing = targetState,
                  let oldHash = action.existingSHA256,
                  action.requiresBackup else {
                try finishAndClear(journal, planID, .failed)
                throw DriverInstallTransactionError.targetStateDoesNotMatchPlan
            }

            // 目标状态已经通过校验，现在登记原目标身份。
            do {
                guard case .existing(let originalMetadata) = targetState else {
                    throw DriverInstallTransactionError.targetStateDoesNotMatchPlan
                }
                try journal.recordOriginalTarget(
                    planID: planID,
                    metadata: originalMetadata
                )
            } catch {
                preserveForRecovery(journal, planID)
                throw error
            }

            // 在创建备份前持久化意图。
            do {
                try journal.advance(planID: planID, to: .backupCreating)
            } catch {
                preserveForRecovery(journal, planID)
                throw error
            }

            do {
                guard let plannedBackupName else {
                    throw DriverInstallTransactionError.invalidTarget
                }

                let createdBackup = try DriverInstallBackup.create(
                    sourcePath: targetPath,
                    expectedSHA256: oldHash,
                    requireRootOwnership: requireRootOwnership,
                    backupName: plannedBackupName
                )

                // 备份路径由备份模块生成；创建后立即记录。
                try journal.recordBackup(
                    planID: planID,
                    path: createdBackup.backupPath,
                    sha256: createdBackup.sha256,
                    size: createdBackup.size
                )

                backup = createdBackup
            } catch {
                // 备份创建或其日志登记失败，可能存在孤立备份。
                // 不自动清除事务记录。
                preserveForRecovery(journal, planID)
                throw error
            }

        default:
            try finishAndClear(journal, planID, .failed)
            throw DriverInstallTransactionError.unsupportedAction
        }

        var installed: DriverInstallAtomicResult?

        do {
            // 安装临时文件名必须先持久化，崩溃后才能定位孤立文件。
            let installTemporaryName =
                ".\((targetPath as NSString).lastPathComponent).install.\(UUID().uuidString)"
            let installTemporaryPath =
                (targetPath as NSString).deletingLastPathComponent
                + "/" + installTemporaryName

            do {
                try journal.setInstallTemporaryPath(
                    planID: planID,
                    path: installTemporaryPath
                )
                try journal.advance(planID: planID, to: .installing)
            } catch {
                preserveForRecovery(journal, planID)
                throw error
            }

            do {
                installed = try DriverInstallAtomicInstaller.install(
                    sourcePath: context.filterSourceURL.path,
                    targetPath: targetPath,
                    expectedSHA256: expectedHash,
                    expectedExistingSHA256: action.existingSHA256,
                    expectedTargetState: targetState,
                    requireRootOwnership: requireRootOwnership,
                    temporaryName: installTemporaryName,
                    beforeCommit: { metadata in
                        try journal.recordPendingInstall(
                            planID: planID,
                            sha256: expectedHash,
                            size: metadata.size,
                            device: metadata.device,
                            inode: metadata.inode
                        )
                    }
                )
            } catch let installerError as DriverInstallAtomicInstallerError {
                // 原子替换已经提交，但后续同步或清理失败。
                if case .committedButNotDurable(let committed, _) = installerError {
                    installed = committed
                    try journal.recordInstalled(
                        planID: planID,
                        sha256: committed.sha256,
                        size: committed.size,
                        device: committed.device,
                        inode: committed.inode
                    )
                }
                throw installerError
            }

            guard let committedInstall = installed else {
                preserveForRecovery(journal, planID)
                throw DriverInstallTransactionError.statusUpdateFailed
            }

            // 安装结果必须持久化后，才能进入成功终态。
            try journal.recordInstalled(
                planID: planID,
                sha256: committedInstall.sha256,
                size: committedInstall.size,
                device: committedInstall.device,
                inode: committedInstall.inode
            )

            // 过滤器已确认安装成功并持久化后才配置队列。
            // 队列失败沿用本 catch 的既有过滤器回滚路径，不新增恢复分支。
            try configureQueueIfNeeded(plan: plan)

            if let preservedQueue = plan.actions.first(where: {
                $0.kind == .preserveExistingQueue
            })?.queueConfiguration {
                // Verify before committing the transaction so a failed readback
                // uses the existing filter rollback path.
                let verified = try DriverInstallAtomicInstaller.verifyExistingTarget(
                    expectedSHA256: expectedHash, requireRootOwnership: requireRootOwnership
                )
                guard verified.device == committedInstall.device,
                      verified.inode == committedInstall.inode,
                      verified.size == committedInstall.size else {
                    throw DriverInstallTransactionError.replacementVerificationFailed
                }
                try CUPSQueueConfigurator.verifyPlannedQueues(
                    plan.actions.filter { $0.kind == .preserveExistingQueue }, runner: queueRunner
                )
                try verifyCreatedQueue(validateQueue(preservedQueue))
            }

            if requireRootOwnership, action.kind == .installFilter {
                // Only a transaction that created the file can claim it for uninstall.
                do {
                    try ManagedQueueRecord.rememberInstalledFilter(committedInstall)
                } catch {
                    if plan.actions.contains(where: { $0.kind == .createQueue }) {
                        throw DriverInstallTransactionError.queueOutcomeRequiresReview
                    }
                    throw error
                }
            }

            try finishAndClear(journal, planID, .succeeded)

            return DriverInstallTransactionResult(
                planID: planID,
                status: .succeeded,
                backupPath: backup?.backupPath,
                installed: committedInstall
            )

        } catch {
            let operationError = error

            if case DriverInstallTransactionError.queueOutcomeRequiresReview = error {
                preserveForRecovery(journal, planID)
                throw operationError
            }

            // Registry 已登记成功终态；清理失败时保留 completed 日志，
            // 交由 RecoveryAuditor 验证，绝不能回滚已提交文件。
            if let transactionError = error as? DriverInstallTransactionError,
               case .journalCleanupFailed = transactionError {
                throw operationError
            }

            guard let committedInstall = installed else {
                // 没有已确认的提交结果。
                // 如果曾创建备份，保留日志供人工处理，避免遗留备份失去关联。
                if backup != nil {
                    preserveForRecovery(journal, planID)
                } else {
                    try finishAndClear(journal, planID, .failed)
                }
                throw operationError
            }

            // 已提交安装：先登记回滚过程中可能遗留的文件路径。
            let targetLeaf = (targetPath as NSString).lastPathComponent
            let targetParent = (targetPath as NSString).deletingLastPathComponent

            let quarantineName = backup == nil
                ? ".\(targetLeaf).rollback.\(UUID().uuidString)"
                : nil

            let restoreTemporaryName = backup != nil
                ? ".\(targetLeaf).restore.\(UUID().uuidString)"
                : nil

            do {
                try journal.setRollbackArtifacts(
                    planID: planID,
                    quarantinePath: quarantineName.map {
                        targetParent + "/" + $0
                    },
                    restoreTemporaryPath: restoreTemporaryName.map {
                        targetParent + "/" + $0
                    }
                )
                try journal.advance(planID: planID, to: .rollbackStarted)
            } catch {
                preserveForRecovery(journal, planID)
                throw operationError
            }

            let rollbackSucceeded: Bool

            if let backup {
                do {
                    try journal.beginRecovery(
                        planID: planID,
                        operation: .restoreOriginalFromBackup
                    )

                    let restored = try DriverInstallAtomicInstaller.restoreExisting(
                        backupPath: backup.backupPath,
                        expectedBackupSHA256: backup.sha256,
                        installed: committedInstall,
                        requireRootOwnership: requireRootOwnership,
                        temporaryName: restoreTemporaryName,
                        onTemporaryReady: { temporary in
                            try journal.recordRecoveryTemporary(
                                planID: planID,
                                sha256: temporary.sha256,
                                size: temporary.size,
                                device: temporary.device,
                                inode: temporary.inode
                            )
                            try journal.advanceRecoveryStage(
                                planID: planID,
                                to: .temporaryReady
                            )
                        },
                        onTargetMutated: {
                            try journal.advanceRecoveryStage(
                                planID: planID,
                                to: .targetMutated
                            )
                        },
                        onCleanupComplete: {
                            try journal.advanceRecoveryStage(
                                planID: planID,
                                to: .cleanupComplete
                            )
                        }
                    )

                    if requireRootOwnership, let original = action.existingFileIdentity {
                        try ManagedQueueRecord.updateFilterOwnership(
                            from: original,
                            to: DriverInstallAtomicResult(
                                targetPath: restored.targetPath, sha256: restored.sha256,
                                size: restored.size, device: restored.device, inode: restored.inode
                            )
                        )
                    }
                    try journal.finishRecovery(planID: planID)
                    rollbackSucceeded = true
                } catch {
                    rollbackSucceeded = false
                }
            } else {
                do {
                    try DriverInstallAtomicRollback.removeInstalledFile(
                        committedInstall,
                        requireRootOwnership: requireRootOwnership,
                        quarantineName: quarantineName
                    )
                    rollbackSucceeded = true
                } catch {
                    rollbackSucceeded = false
                }
            }

            guard rollbackSucceeded else {
                preserveForRecovery(journal, planID)
                throw operationError
            }

            do {
                try journal.advance(planID: planID, to: .rolledBack)
                try finishAndClear(journal, planID, .rolledBack)
            } catch {
                // Registry 已登记 rolledBack 后，仅清理日志失败：
                // 保留 rolledBack 记录供审计，不得再改成 recoveryFailed。
                if let transactionError = error as? DriverInstallTransactionError,
                   case .journalCleanupFailed = transactionError {
                    // Intentionally keep the terminal journal record.
                } else {
                    // 回滚可能已完成，但终态日志未能可靠落盘。
                    // 保留记录，阻断后续执行。
                    preserveForRecovery(journal, planID)
                }
            }

            throw operationError
        }
    }

    /// 只处理 .createQueue；.preserveExistingQueue / .manualReview 保持原样。
    private func configureQueueIfNeeded(plan: InstallPlan) throws {
        guard let action = plan.actions.first(where: {
            $0.kind == .createQueue
        }) else {
            return
        }

        guard let configuration = action.queueConfiguration else {
            throw DriverInstallTransactionError.invalidTarget
        }

        let parameters: ValidatedQueueParameters
        do {
            parameters = try validateQueue(configuration)
        } catch {
            throw DriverInstallTransactionError.invalidTarget
        }

        try journal.recordQueueCreation(planID: plan.id, configuration: configuration)

        do {
            _ = try CUPSQueueConfigurator.createQueue(parameters, runner: queueRunner)
        } catch CUPSQueueConfiguratorError.creationFailed {
            guard CUPSQueueConfigurator.queueExists(parameters.queueName, runner: queueRunner) == .missing else {
                throw DriverInstallTransactionError.queueOutcomeRequiresReview
            }
            do {
                try journal.clearQueueCreationAfterConfirmedAbsence(planID: plan.id)
            } catch {
                throw DriverInstallTransactionError.queueOutcomeRequiresReview
            }
            throw CUPSQueueConfiguratorError.creationFailed
        } catch {
            throw DriverInstallTransactionError.queueOutcomeRequiresReview
        }

        do {
            let ownership = try captureQueueOwnership(configuration, plan.printerConfiguration?.printerUUID)
            try verifyCreatedQueue(parameters)
            try journal.recordCreatedQueueOwnership(planID: plan.id, ownership: ownership)
            try persistQueueOwnership(ownership, configuration)
        } catch {
            // The queue may still reference the installed filter.
            throw DriverInstallTransactionError.queueOutcomeRequiresReview
        }
    }

    private func finishAndClear(
        _ journal: DriverInstallTransactionJournal,
        _ planID: UUID,
        _ status: InstallPlanExecutionStatus
    ) throws {
        switch status {
        case .succeeded:
            try journal.advance(planID: planID, to: .completed)

        case .rolledBack:
            try journal.advance(planID: planID, to: .rolledBack)

        case .failed:
            try journal.advance(planID: planID, to: .failed)
            try finish(planID, status)
            return

        default:
            throw DriverInstallTransactionError.statusUpdateFailed
        }

        try finish(planID, status)

        do {
            try journal.clear(planID: planID)
        } catch {
            // Registry 已经进入不可逆终态。保留 completed / rolledBack 日志。
            throw DriverInstallTransactionError.journalCleanupFailed
        }
    }

    private func preserveForRecovery(
        _ journal: DriverInstallTransactionJournal,
        _ planID: UUID
    ) {
        // 两项操作均尽力执行；任何失败都不能继续清除日志。
        try? journal.advance(planID: planID, to: .recoveryRequired)
        try? finish(planID, .recoveryFailed)
    }

    private func finish(
        _ planID: UUID,
        _ status: InstallPlanExecutionStatus
    ) throws {
        do {
            try registry.finishExecution(for: planID, with: status)
        } catch {
            throw DriverInstallTransactionError.statusUpdateFailed
        }
    }
}
