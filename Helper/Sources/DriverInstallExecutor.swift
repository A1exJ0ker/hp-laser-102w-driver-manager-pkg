import Foundation

enum DriverInstallExecutorError: Error, Sendable {
    case invalidDriver
    case invalidActions
    case invalidAction(String)
    case resourceUnavailable
    case resourceNotRegular
    case resourceHashMismatch
    case targetStateChanged
    case queueActionNotSupported
    case configurationChanged
}

struct DriverInstallExecutionContext: Sendable {
    let plan: InstallPlan
    let filterSourceURL: URL
}

final class DriverInstallExecutor {
    private let registry: InstallPlanRegistry
    private let resourceRootProvider: () -> URL?
    private let fileValidator: (URL) -> Bool
    private let hashProvider: (URL) -> String?
    private let targetStateVerifier: (InstallPlan) throws -> Void

    init(
        registry: InstallPlanRegistry = .shared,
        resourceRootProvider: @escaping () -> URL? = {
            AppResourceLocator.locateDriverRoot(preferPKG: true)
        },
        fileValidator: @escaping (URL) -> Bool = {
            DriverResourceIntegrity.isRegularFileWithoutSymlink($0)
        },
        hashProvider: @escaping (URL) -> String? = {
            DriverResourceIntegrity.sha256(of: $0)
        },
        targetStateVerifier: ((InstallPlan) throws -> Void)? = nil
    ) {
        self.registry = registry
        self.resourceRootProvider = resourceRootProvider
        self.fileValidator = fileValidator
        self.hashProvider = hashProvider
        self.targetStateVerifier = targetStateVerifier ?? Self.verifyPlanTargetState
    }

    // Claims and validates a plan. No system files are modified here.
    // A successful return leaves the registry status as .executing.
    // Registry-level tests may omit the configuration; production callers must
    // pass the snapshot built from the fixed CLI arguments.
    func claimAndValidate(
        planID: UUID,
        configuration: InstallConfigurationSnapshot? = nil
    ) throws -> DriverInstallExecutionContext {

        let plan = try registry.beginExecution(for: planID)

        do {
            // 配置比对必须在任何计划/状态/文件校验之前；失败时由下方 catch 释放计划。
            guard plan.matches(configuration: configuration) else {
                throw DriverInstallExecutorError.configurationChanged
            }

            try validatePlan(plan)
            try targetStateVerifier(plan)

            guard let resourceRoot = resourceRootProvider() else {
                throw DriverInstallExecutorError.resourceUnavailable
            }

            let filterURL = resourceRoot
                .appendingPathComponent(
                    DriverResourceIntegrity.expectedFilterPath
                )
                .standardizedFileURL

            guard fileValidator(filterURL) else {
                throw DriverInstallExecutorError.resourceNotRegular
            }

            guard hashProvider(filterURL)
                == DriverResourceIntegrity.expectedFilterSHA256 else {
                throw DriverInstallExecutorError.resourceHashMismatch
            }

            return DriverInstallExecutionContext(
                plan: plan,
                filterSourceURL: filterURL
            )
        } catch {
            try? registry.finishExecution(
                for: planID,
                with: .failed
            )
            throw error
        }
    }

    private static func verifyPlanTargetState(_ plan: InstallPlan) throws {
        for action in plan.actions {
            switch action.kind {
            case .installFilter:
                guard action.existingFileIdentity == nil else {
                    throw DriverInstallExecutorError.invalidAction(action.id)
                }
                try DriverInstallAtomicInstaller.verifyTargetAbsent()

            case .replaceFilter, .keepExistingFilter:
                guard let identity = action.existingFileIdentity,
                      identity.targetPath == DriverResourceIntegrity.expectedFilterInstallPath,
                      identity.sha256 == action.existingSHA256,
                      identity.sha256.count == 64,
                      identity.sha256.allSatisfy({ $0.isHexDigit }) else {
                    throw DriverInstallExecutorError.invalidAction(action.id)
                }

                let current = try DriverInstallAtomicInstaller.verifyExistingTarget(
                    expectedSHA256: identity.sha256,
                    requireRootOwnership: false
                )

                guard current.size == identity.size,
                      current.device == identity.device,
                      current.inode == identity.inode else {
                    throw DriverInstallExecutorError.targetStateChanged
                }

            case .preserveExistingQueue, .manualReview:
                break

            case .createQueue:
                // 队列配置由固定 CLI 自行推导并全量校验；
                // 计划中的 ppdSourcePath / ppdSHA256 都不作为信任依据。
                guard let configuration = action.queueConfiguration else {
                    throw DriverInstallExecutorError.invalidAction(action.id)
                }

                do {
                    _ = try CUPSQueueConfigurator.validate(
                        configuration: configuration
                    )
                } catch {
                    throw DriverInstallExecutorError.invalidAction(action.id)
                }
            }
        }
    }

    private func validatePlan(_ plan: InstallPlan) throws {
        guard plan.driverID == DriverResourceIntegrity.expectedDriverID else {
            throw DriverInstallExecutorError.invalidDriver
        }

        guard !plan.actions.isEmpty else {
            throw DriverInstallExecutorError.invalidActions
        }

        var seenIDs = Set<String>()
        var filterActionCount = 0
        var queueActionCount = 0

        for action in plan.actions {
            guard seenIDs.insert(action.id).inserted else {
                throw DriverInstallExecutorError.invalidActions
            }

            switch action.kind {
            case .installFilter:
                filterActionCount += 1
                guard
                    action.targetPath == DriverResourceIntegrity.expectedFilterInstallPath,
                    action.expectedSHA256 == DriverResourceIntegrity.expectedFilterSHA256,
                    action.existingSHA256 == nil,
                    !action.requiresBackup
                else {
                    throw DriverInstallExecutorError.invalidAction(action.id)
                }

            case .replaceFilter:
                filterActionCount += 1
                guard
                    action.targetPath == DriverResourceIntegrity.expectedFilterInstallPath,
                    action.expectedSHA256 == DriverResourceIntegrity.expectedFilterSHA256,
                    let oldHash = action.existingSHA256,
                    DriverResourceIntegrity.isValidSHA256(oldHash),
                    oldHash != DriverResourceIntegrity.expectedFilterSHA256,
                    action.requiresBackup
                else {
                    throw DriverInstallExecutorError.invalidAction(action.id)
                }

            case .keepExistingFilter:
                filterActionCount += 1
                guard
                    action.targetPath == DriverResourceIntegrity.expectedFilterInstallPath,
                    action.expectedSHA256 == DriverResourceIntegrity.expectedFilterSHA256,
                    action.existingSHA256 == DriverResourceIntegrity.expectedFilterSHA256,
                    !action.requiresBackup
                else {
                    throw DriverInstallExecutorError.invalidAction(action.id)
                }

            case .preserveExistingQueue:
                queueActionCount += 1
                guard
                    action.targetPath == nil,
                    action.expectedSHA256 == nil,
                    action.existingSHA256 == nil,
                    !action.requiresBackup
                else {
                    throw DriverInstallExecutorError.invalidAction(action.id)
                }

            case .createQueue:
                queueActionCount += 1
                guard let queueConfiguration = action.queueConfiguration else {
                    throw DriverInstallExecutorError.invalidAction(action.id)
                }

                guard queueConfiguration.queueName.count > 0,
                      queueConfiguration.deviceURI.count > 0,
                      queueConfiguration.displayName.count > 0 else {
                    throw DriverInstallExecutorError.invalidAction(action.id)
                }

                // PPD 路径与哈希的信任判定统一由 CUPSQueueConfigurator.validate
                // 在目标状态校验阶段完成，此处只做计划字段的非空校验。

            case .manualReview:
                throw DriverInstallExecutorError.invalidAction(action.id)
            }
        }

        guard filterActionCount == 1, queueActionCount <= 1 else {
            throw DriverInstallExecutorError.invalidActions
        }
    }
}
