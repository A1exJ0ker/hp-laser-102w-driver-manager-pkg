import Foundation

// MARK: - Preflight

enum InstallCheckStatus: String, Codable, Sendable {
    case passed
    case info
    case warning
    case failed
    case blocked
    case unableToCheck
}

struct InstallPreflightItem: Codable, Sendable, Identifiable {
    let id: String
    let title: String
    let status: InstallCheckStatus
    let summary: String
    let details: String
    let expected: String?
    let actual: String?
}

// MARK: - Printer configuration snapshot

struct InstallConfigurationSnapshot: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    let displayName: String
    let queueName: String
    let deviceURI: String
    let changeToken: String
    let connectionState: PrinterConnectionState?
    let printerUUID: UUID?

    init(configuration: PrinterConfiguration, connectionState: PrinterConnectionState? = nil) {
        self.id = configuration.id
        self.displayName = configuration.displayName
        self.queueName = configuration.queueName
        self.deviceURI = configuration.deviceURI
        self.changeToken = configuration.changeToken
        self.connectionState = connectionState
        self.printerUUID = configuration.printerUUID
    }

    init(
        id: UUID,
        displayName: String,
        queueName: String,
        deviceURI: String,
        changeToken: String,
        connectionState: PrinterConnectionState?,
        printerUUID: UUID?
    ) {
        self.id = id
        self.displayName = displayName
        self.queueName = queueName
        self.deviceURI = deviceURI
        self.changeToken = changeToken
        self.connectionState = connectionState
        self.printerUUID = printerUUID
    }
}

// MARK: - Install Plan

enum InstallRiskLevel: String, Codable, Sendable {
    case low
    case moderate
    case high
}

enum InstallActionKind: String, Codable, Sendable {
    case installFilter
    case replaceFilter
    case keepExistingFilter
    case createQueue
    case preserveExistingQueue
    case manualReview
}

struct InstallQueueConfiguration: Codable, Sendable, Equatable {
    let queueName: String
    let deviceURI: String
    let displayName: String
    let ppdSourcePath: String?
    let ppdSHA256: String?
    let cupsFilterPath: String?
}

struct InstallTargetFileIdentity: Codable, Sendable, Equatable {
    let targetPath: String
    let sha256: String
    let size: Int64
    let device: UInt64
    let inode: UInt64
}

struct InstallAction: Codable, Sendable, Identifiable {
    let id: String
    let kind: InstallActionKind
    let title: String
    let details: String

    // 目标路径由固定 CLI 生成和校验，不接受 App 任意指定的路径。
    let targetPath: String?

    let expectedSHA256: String?
    let existingSHA256: String?
    let requiresBackup: Bool
    var existingFileIdentity: InstallTargetFileIdentity? = nil
    var queueConfiguration: InstallQueueConfiguration? = nil
}

struct InstallPlan: Codable, Sendable, Identifiable {
    let id: UUID
    let driverID: String
    let driverName: String

    let createdAt: Date
    let expiresAt: Date

    let riskLevel: InstallRiskLevel
    let summary: String
    let actions: [InstallAction]
    var printerConfiguration: InstallConfigurationSnapshot? = nil

    var isExpired: Bool {
        Date() >= expiresAt
    }

    var keepsFilterForQueueConfiguration: Bool {
        guard actions.count == 2,
              actions.contains(where: { $0.kind == .keepExistingFilter }) else {
            return false
        }
        return actions.contains {
            ($0.kind == .createQueue || $0.kind == .preserveExistingQueue)
                && $0.queueConfiguration != nil
        }
    }

    var upgradesFilterForExistingQueue: Bool {
        actions.count == 2
            && actions.contains { $0.kind == .replaceFilter }
            && actions.contains { $0.kind == .preserveExistingQueue && $0.queueConfiguration != nil }
    }

    var installsMissingFilter: Bool {
        actions.count == 2 && actions.contains { $0.kind == .installFilter }
            && actions.contains {
                ($0.kind == .createQueue || $0.kind == .preserveExistingQueue) && $0.queueConfiguration != nil
            }
    }

    var installsFilterAndCreatesQueue: Bool {
        installsMissingFilter && actions.contains { $0.kind == .createQueue }
    }

    var restoresFilterForExistingQueue: Bool {
        installsMissingFilter && actions.contains { $0.kind == .preserveExistingQueue }
    }

    func matches(
        configuration: InstallConfigurationSnapshot?
    ) -> Bool {
        guard let plannedConfiguration = printerConfiguration else {
            return configuration == nil
        }

        guard let configuration else { return false }
        // `id` is an App-side storage identifier. The CLI reconstructs a
        // stable ID from changeToken, so it must not participate in the
        // cross-process configuration match.
        return plannedConfiguration.displayName == configuration.displayName
            && plannedConfiguration.queueName == configuration.queueName
            && plannedConfiguration.deviceURI == configuration.deviceURI
            && plannedConfiguration.changeToken == configuration.changeToken
            && plannedConfiguration.printerUUID == configuration.printerUUID
    }
}

// MARK: - Install Execution Status

enum InstallPlanExecutionStatus: String, Codable, Sendable {
    case pending
    case executing
    case succeeded
    case failed
    case rolledBack
    case recoveryFailed
    case expired
}

// MARK: - Preflight Report

struct InstallPreflightReport: Codable, Sendable {
    let generatedAt: Date
    let overallStatus: InstallCheckStatus
    let canProceed: Bool

    let items: [InstallPreflightItem]
    let plan: InstallPlan?

    /// 面向用户的阻断摘要。错误信息只给出“预检失败”会让用户无法判断
    /// 是打印机离线、配置变化还是系统资源异常。
    var blockingSummary: String {
        let blockingItems = items.filter {
            $0.status == .blocked
                || $0.status == .failed
                || $0.status == .unableToCheck
        }

        guard !blockingItems.isEmpty else {
            return "预检未生成可执行计划"
        }

        let summaries = blockingItems.prefix(3).map {
            "\($0.title)：\($0.summary)"
        }
        let remaining = blockingItems.count - summaries.count
        if remaining > 0 {
            return summaries.joined(separator: "；") + "；另有 \(remaining) 项未通过"
        }
        return summaries.joined(separator: "；")
    }
}


enum InstallExecutionGateStatus: String, Codable, Sendable {
    case blockedRecoveryProtectionIncomplete
    case readyForQueueConfiguration
}

enum DriverInstallRecoveryStatus: String, Codable, Sendable {
    case noPendingTransaction
    case confirmedCompleted
    case safeRollback
    case manualIntervention
}

struct DriverInstallRecoveryReport: Codable, Sendable {
    let generatedAt: Date
    let status: DriverInstallRecoveryStatus
    let planID: UUID?
    let phase: String?
    let targetPath: String?
    let reason: String
    let canExecute: Bool
}

extension DriverInstallRecoveryReport {
    /// 审计报告本身保持只读且保守；只有转换后的执行门禁才把
    /// `noPendingTransaction` 解释为允许开始新的写入事务。
    var executionGateReport: DriverInstallRecoveryReport {
        DriverInstallRecoveryReport(
            generatedAt: generatedAt,
            status: status,
            planID: planID,
            phase: phase,
            targetPath: targetPath,
            reason: reason,
            canExecute: status == .noPendingTransaction
        )
    }
}

struct InstallExecutionGateReport: Codable, Sendable {
    let generatedAt: Date
    let canExecute: Bool
    let status: InstallExecutionGateStatus
    let reason: String
    let recoveryReport: DriverInstallRecoveryReport?
    var supportsFirstInstall: Bool? = nil
    var supportsFilterRepair: Bool? = nil
    var supportsFilterUpgrade: Bool? = nil

    func allows(_ plan: InstallPlan) -> Bool {
        canExecute && (plan.keepsFilterForQueueConfiguration
            || (supportsFirstInstall == true && plan.installsFilterAndCreatesQueue)
            || (supportsFilterRepair == true && plan.restoresFilterForExistingQueue)
            || (supportsFilterUpgrade == true && plan.upgradesFilterForExistingQueue))
    }
}

// MARK: - Post-install read-only verification

/// 安装后只读核验的一项结果。字段与 InstallPreflightItem 对齐，便于 UI 复用。
struct PostInstallCheckItem: Codable, Sendable, Identifiable {
    let id: String
    let title: String
    let status: InstallCheckStatus
    let summary: String
    let details: String
    let expected: String?
    let actual: String?
}

/// 安装后只读核验报告。
///
/// succeeded 只表示“读回的系统状态与计划期望一致”，
/// 不声称真实打印成功；canConclude=false 表示证据不足，既不冒充成功也不冒充失败。
struct PostInstallVerificationReport: Codable, Sendable {
    let generatedAt: Date
    let items: [PostInstallCheckItem]
    let overallStatus: InstallCheckStatus
    let succeeded: Bool
    let canConclude: Bool
}
