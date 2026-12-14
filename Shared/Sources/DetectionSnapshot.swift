import Foundation

/// 检测结果的三值语义。
///
/// - success：命令明确成功且输出可解析、或文件明确存在且校验通过。
/// - failure：命令明确返回“目标不存在”一类确定结论、或文件明确缺失/哈希确定不匹配。
/// - unknown：命令启动失败、超时、非零退出但不是明确的缺失错误、输出无法解析、
///   文件不可读、哈希计算失败等。**严禁把 unknown 降级为 success 或 failure**；
///   unknown 只表示“证据不足”，既不冒充通过，也不冒充失败。
enum DetectionTriState: String, Codable, Sendable {
    case success
    case failure
    case unknown
}

/// 单个驱动相关资源的只读检查事实。
///
/// 所有字段都是一次性检测的不可变结果，供诊断、预检和阶段 B 的 App 展示层共享，
/// 避免每条链路各自重复调用命令或重复计算摘要。
struct ResourceInspection: Codable, Sendable, Equatable {
    let path: String
    let exists: Bool
    let isRegularFileWithoutSymlink: Bool
    let sha256: String?
    let expectedSHA256: String
    let matches: DetectionTriState
    let fileType: String?
    let hasExecutableBit: Bool?

    /// POSIX 权限位（八进制数值的十进制表示），用于保留既有诊断文案。
    let permissions: Int?
    /// root:wheel 一类归属说明，用于保留既有诊断文案。
    let ownershipDescription: String?
}

/// 对 App 解释 PPD 文本得到的只读事实。
///
/// 字段与 App 中的 `PPDDetails` 一致，但 Shared 模块不能引用 App target 的类型，
/// 因此使用结构等价的 Shared 类型；阶段 B 接线时按字段直接映射即可。
struct DetectionPPDDetails: Codable, Sendable, Equatable {
    let manufacturer: String?
    let modelName: String?
    let nickName: String?
    let filterPaths: [String]
}

/// 一个 CUPS 队列的只读检测事实。
struct QueueDetection: Codable, Sendable, Equatable, Identifiable {
    var id: String { queueName }

    let queueName: String
    let ownershipRaw: String
    let exists: DetectionTriState
    let enabled: DetectionTriState
    let accepting: DetectionTriState
    let deviceURI: String?
    let ppdPath: String
    let ppdExists: Bool
    let ppdDetails: DetectionPPDDetails?
    let missingFilterPaths: [String]
    let duplicateQueueNames: [String]

    /// lpstat -p <name> -l 的原始输出，用于保留既有诊断详情文案。
    let detail: String
}

/// 固定 CLI 一次检测产生的单一事实快照。
///
/// 快照只提供诊断信息。`gateCanExecute` 反映采集时的门禁状态，`canExecute` 恒为 false。
/// 本类型不提供任何可以把它们设为 true 的初始化参数、setter 或推导路径；
/// 自定义 `init(from:)` 会忽略外部载荷中的对应取值并强制写为 false，
/// 即使快照 JSON 被篡改也不会变成执行许可。
struct DetectionSnapshot: Codable, Sendable, Equatable {

    let schemaVersion: Int
    let generatedAt: Date
    let configurationChangeToken: String
    let printerConnection: PrinterConnectionState?
    let driverID: String
    let driverName: String
    let bundledDriverVersion: String?
    let macOSVersion: String
    let meetsMinimumMacOS: DetectionTriState
    let architecture: String
    let helperIsRoot: DetectionTriState
    let driverRootResolved: Bool
    let manifestValid: DetectionTriState
    let manifestErrors: [String]
    let embeddedFilter: ResourceInspection
    let embeddedPPD: ResourceInspection
    let systemFilter: ResourceInspection
    let systemPPD: ResourceInspection
    let scheduler: DetectionTriState
    let targetQueueName: String?
    let targetQueue: QueueDetection?
    let allQueues: [QueueDetection]
    let recoveryStatus: DriverInstallRecoveryStatus
    let gateStatus: InstallExecutionGateStatus
    let gateCanExecute: Bool
    let canProducePlan: Bool
    let canExecute: Bool
    let blockingReasons: [String]
    let unknownReasons: [String]

    // 下列字段保留既有报告所需的只读细节，确保消费方无需再次执行命令或计算哈希。
    let schedulerDetail: String
    let queueDetail: String
    let queueAcceptingDetail: String
    let queueEnumeration: DetectionTriState
    let embeddedPPDConfiguration: [String: Bool]
    let systemPPDConfiguration: [String: Bool]
    let targetDirectoryStatus: DetectionTriState
    let targetDirectoryDetail: String
    let systemFilterIdentity: InstallTargetFileIdentity?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case generatedAt
        case configurationChangeToken
        case printerConnection
        case driverID
        case driverName
        case bundledDriverVersion
        case macOSVersion
        case meetsMinimumMacOS
        case architecture
        case helperIsRoot
        case driverRootResolved
        case manifestValid
        case manifestErrors
        case embeddedFilter
        case embeddedPPD
        case systemFilter
        case systemPPD
        case scheduler
        case targetQueueName
        case targetQueue
        case allQueues
        case recoveryStatus
        case gateStatus
        case gateCanExecute
        case canProducePlan
        case canExecute
        case blockingReasons
        case unknownReasons
        case schedulerDetail
        case queueDetail
        case queueAcceptingDetail
        case queueEnumeration
        case embeddedPPDConfiguration
        case systemPPDConfiguration
        case targetDirectoryStatus
        case targetDirectoryDetail
        case systemFilterIdentity
    }

    /// 执行许可由固定 CLI 在收到写请求时重新判断。
    init(
        generatedAt: Date,
        configurationChangeToken: String,
        driverID: String,
        driverName: String,
        macOSVersion: String,
        meetsMinimumMacOS: DetectionTriState,
        architecture: String,
        helperIsRoot: DetectionTriState,
        driverRootResolved: Bool,
        manifestValid: DetectionTriState,
        manifestErrors: [String],
        embeddedFilter: ResourceInspection,
        embeddedPPD: ResourceInspection,
        systemFilter: ResourceInspection,
        systemPPD: ResourceInspection,
        scheduler: DetectionTriState,
        targetQueueName: String?,
        targetQueue: QueueDetection?,
        allQueues: [QueueDetection],
        recoveryStatus: DriverInstallRecoveryStatus,
        gateStatus: InstallExecutionGateStatus,
        canProducePlan: Bool,
        blockingReasons: [String],
        unknownReasons: [String],
        schedulerDetail: String,
        queueDetail: String,
        queueAcceptingDetail: String,
        queueEnumeration: DetectionTriState,
        embeddedPPDConfiguration: [String: Bool],
        systemPPDConfiguration: [String: Bool],
        targetDirectoryStatus: DetectionTriState,
        targetDirectoryDetail: String,
        systemFilterIdentity: InstallTargetFileIdentity?,
        printerConnection: PrinterConnectionState? = nil,
        bundledDriverVersion: String? = nil
    ) {
        self.schemaVersion = 1
        self.generatedAt = generatedAt
        self.configurationChangeToken = configurationChangeToken
        self.printerConnection = printerConnection
        self.driverID = driverID
        self.driverName = driverName
        self.bundledDriverVersion = bundledDriverVersion
        self.macOSVersion = macOSVersion
        self.meetsMinimumMacOS = meetsMinimumMacOS
        self.architecture = architecture
        self.helperIsRoot = helperIsRoot
        self.driverRootResolved = driverRootResolved
        self.manifestValid = manifestValid
        self.manifestErrors = manifestErrors
        self.embeddedFilter = embeddedFilter
        self.embeddedPPD = embeddedPPD
        self.systemFilter = systemFilter
        self.systemPPD = systemPPD
        self.scheduler = scheduler
        self.targetQueueName = targetQueueName
        self.targetQueue = targetQueue
        self.allQueues = allQueues
        self.recoveryStatus = recoveryStatus
        self.gateStatus = gateStatus
        self.gateCanExecute = gateStatus == .readyForQueueConfiguration
        self.canProducePlan = canProducePlan
        self.canExecute = false
        self.blockingReasons = blockingReasons
        self.unknownReasons = unknownReasons
        self.schedulerDetail = schedulerDetail
        self.queueDetail = queueDetail
        self.queueAcceptingDetail = queueAcceptingDetail
        self.queueEnumeration = queueEnumeration
        self.embeddedPPDConfiguration = embeddedPPDConfiguration
        self.systemPPDConfiguration = systemPPDConfiguration
        self.targetDirectoryStatus = targetDirectoryStatus
        self.targetDirectoryDetail = targetDirectoryDetail
        self.systemFilterIdentity = systemFilterIdentity
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(
            Int.self, forKey: .schemaVersion
        ) ?? 1
        generatedAt = try container.decode(Date.self, forKey: .generatedAt)
        configurationChangeToken = try container.decode(
            String.self, forKey: .configurationChangeToken
        )
        printerConnection = try container.decodeIfPresent(
            PrinterConnectionState.self, forKey: .printerConnection
        )
        driverID = try container.decodeIfPresent(
            String.self, forKey: .driverID
        ) ?? DriverResourceIntegrity.expectedDriverID
        driverName = try container.decodeIfPresent(
            String.self, forKey: .driverName
        ) ?? "HP Laser 102w"
        bundledDriverVersion = try container.decodeIfPresent(String.self, forKey: .bundledDriverVersion)
        macOSVersion = try container.decode(String.self, forKey: .macOSVersion)
        meetsMinimumMacOS = try container.decode(
            DetectionTriState.self, forKey: .meetsMinimumMacOS
        )
        architecture = try container.decode(String.self, forKey: .architecture)
        helperIsRoot = try container.decode(
            DetectionTriState.self, forKey: .helperIsRoot
        )
        driverRootResolved = try container.decode(
            Bool.self, forKey: .driverRootResolved
        )
        manifestValid = try container.decode(
            DetectionTriState.self, forKey: .manifestValid
        )
        manifestErrors = try container.decode(
            [String].self, forKey: .manifestErrors
        )
        embeddedFilter = try container.decode(
            ResourceInspection.self, forKey: .embeddedFilter
        )
        embeddedPPD = try container.decode(
            ResourceInspection.self, forKey: .embeddedPPD
        )
        systemFilter = try container.decode(
            ResourceInspection.self, forKey: .systemFilter
        )
        systemPPD = try container.decode(
            ResourceInspection.self, forKey: .systemPPD
        )
        scheduler = try container.decode(
            DetectionTriState.self, forKey: .scheduler
        )
        targetQueueName = try container.decodeIfPresent(
            String.self, forKey: .targetQueueName
        )
        targetQueue = try container.decodeIfPresent(
            QueueDetection.self, forKey: .targetQueue
        )
        allQueues = try container.decodeIfPresent(
            [QueueDetection].self, forKey: .allQueues
        ) ?? []
        recoveryStatus = try container.decodeIfPresent(
            DriverInstallRecoveryStatus.self, forKey: .recoveryStatus
        ) ?? .manualIntervention
        gateStatus = try container.decodeIfPresent(
            InstallExecutionGateStatus.self, forKey: .gateStatus
        ) ?? .blockedRecoveryProtectionIncomplete

        // 即使载荷声称放行，也绝不恢复执行许可。
        _ = try container.decodeIfPresent(Bool.self, forKey: .gateCanExecute)
        _ = try container.decodeIfPresent(Bool.self, forKey: .canExecute)
        gateCanExecute = gateStatus == .readyForQueueConfiguration
        canExecute = false

        canProducePlan = try container.decodeIfPresent(
            Bool.self, forKey: .canProducePlan
        ) ?? false
        blockingReasons = try container.decodeIfPresent(
            [String].self, forKey: .blockingReasons
        ) ?? []
        unknownReasons = try container.decodeIfPresent(
            [String].self, forKey: .unknownReasons
        ) ?? []
        schedulerDetail = try container.decodeIfPresent(
            String.self, forKey: .schedulerDetail
        ) ?? ""
        queueDetail = try container.decodeIfPresent(
            String.self, forKey: .queueDetail
        ) ?? ""
        queueAcceptingDetail = try container.decodeIfPresent(
            String.self, forKey: .queueAcceptingDetail
        ) ?? ""
        queueEnumeration = try container.decodeIfPresent(
            DetectionTriState.self, forKey: .queueEnumeration
        ) ?? .unknown
        embeddedPPDConfiguration = try container.decodeIfPresent(
            [String: Bool].self, forKey: .embeddedPPDConfiguration
        ) ?? [:]
        systemPPDConfiguration = try container.decodeIfPresent(
            [String: Bool].self, forKey: .systemPPDConfiguration
        ) ?? [:]
        targetDirectoryStatus = try container.decodeIfPresent(
            DetectionTriState.self, forKey: .targetDirectoryStatus
        ) ?? .unknown
        targetDirectoryDetail = try container.decodeIfPresent(
            String.self, forKey: .targetDirectoryDetail
        ) ?? ""
        systemFilterIdentity = try container.decodeIfPresent(
            InstallTargetFileIdentity.self, forKey: .systemFilterIdentity
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(generatedAt, forKey: .generatedAt)
        try container.encode(configurationChangeToken, forKey: .configurationChangeToken)
        try container.encode(driverID, forKey: .driverID)
        try container.encode(driverName, forKey: .driverName)
        try container.encodeIfPresent(bundledDriverVersion, forKey: .bundledDriverVersion)
        try container.encode(macOSVersion, forKey: .macOSVersion)
        try container.encode(meetsMinimumMacOS, forKey: .meetsMinimumMacOS)
        try container.encode(architecture, forKey: .architecture)
        try container.encode(helperIsRoot, forKey: .helperIsRoot)
        try container.encode(driverRootResolved, forKey: .driverRootResolved)
        try container.encode(manifestValid, forKey: .manifestValid)
        try container.encode(manifestErrors, forKey: .manifestErrors)
        try container.encode(embeddedFilter, forKey: .embeddedFilter)
        try container.encode(embeddedPPD, forKey: .embeddedPPD)
        try container.encode(systemFilter, forKey: .systemFilter)
        try container.encode(systemPPD, forKey: .systemPPD)
        try container.encode(scheduler, forKey: .scheduler)
        try container.encodeIfPresent(targetQueueName, forKey: .targetQueueName)
        try container.encodeIfPresent(targetQueue, forKey: .targetQueue)
        try container.encode(allQueues, forKey: .allQueues)
        try container.encode(recoveryStatus, forKey: .recoveryStatus)
        try container.encode(gateStatus, forKey: .gateStatus)
        try container.encode(gateCanExecute, forKey: .gateCanExecute)
        try container.encode(canProducePlan, forKey: .canProducePlan)
        try container.encode(false, forKey: .canExecute)
        try container.encode(blockingReasons, forKey: .blockingReasons)
        try container.encode(unknownReasons, forKey: .unknownReasons)
        try container.encode(schedulerDetail, forKey: .schedulerDetail)
        try container.encode(queueDetail, forKey: .queueDetail)
        try container.encode(queueAcceptingDetail, forKey: .queueAcceptingDetail)
        try container.encode(queueEnumeration, forKey: .queueEnumeration)
        try container.encode(embeddedPPDConfiguration, forKey: .embeddedPPDConfiguration)
        try container.encode(systemPPDConfiguration, forKey: .systemPPDConfiguration)
        try container.encode(targetDirectoryStatus, forKey: .targetDirectoryStatus)
        try container.encode(targetDirectoryDetail, forKey: .targetDirectoryDetail)
        try container.encodeIfPresent(systemFilterIdentity, forKey: .systemFilterIdentity)
    }
}
