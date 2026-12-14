import Foundation
import CryptoKit

/// Fixed install root shared by the resource-root whitelist and uninstall.
/// Keep in sync with `AppResourceLocator.pkgInstallRoot`.
private let managedInstallRoot = "/Library/Printers/HP-Laser-102w"

private enum CLIError: Error, LocalizedError {
    case invalidArguments(String)
    case requiresRoot(String)
    case unknownCommand(String)

    var errorDescription: String? {
        switch self {
        case .invalidArguments(let message), .requiresRoot(let message):
            return message
        case .unknownCommand(let command):
            return "unknown command: \(command)"
        }
    }
}

private struct AnyEncodable: Encodable {
    let value: Any

    init(_ value: Any) {
        self.value = value
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if value is NSNull {
            try container.encodeNil()
        } else if let stringValue = value as? String {
            try container.encode(stringValue)
        } else if let boolValue = value as? Bool {
            try container.encode(boolValue)
        } else if let intValue = value as? Int {
            try container.encode(intValue)
        } else if let int8Value = value as? Int8 {
            try container.encode(int8Value)
        } else if let int16Value = value as? Int16 {
            try container.encode(int16Value)
        } else if let int32Value = value as? Int32 {
            try container.encode(int32Value)
        } else if let int64Value = value as? Int64 {
            try container.encode(int64Value)
        } else if let uintValue = value as? UInt {
            try container.encode(uintValue)
        } else if let uint8Value = value as? UInt8 {
            try container.encode(uint8Value)
        } else if let uint16Value = value as? UInt16 {
            try container.encode(uint16Value)
        } else if let uint32Value = value as? UInt32 {
            try container.encode(uint32Value)
        } else if let uint64Value = value as? UInt64 {
            try container.encode(uint64Value)
        } else if let doubleValue = value as? Double {
            try container.encode(doubleValue)
        } else if let floatValue = value as? Float {
            try container.encode(floatValue)
        } else if let data = value as? Data {
            try container.encode(data.base64EncodedString())
        } else if let date = value as? Date {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            try container.encode(formatter.string(from: date))
        } else if let encodable = value as? Encodable {
            try encodable.encode(to: encoder)
        } else if let array = value as? [Any] {
            try container.encode(array.map(AnyEncodable.init))
        } else if let dict = value as? [String: Any] {
            try container.encode(dict.mapValues(AnyEncodable.init))
        } else {
            throw EncodingError.invalidValue(
                value,
                .init(
                    codingPath: encoder.codingPath,
                    debugDescription: "unsupported JSON value"
                )
            )
        }
    }
}

private struct CLIResponse: Encodable {
    let command: String
    let ok: Bool
    let effectiveUID: Int
    let realUID: Int
    let status: String
    let message: String
    let data: [String: AnyEncodable]
    let error: String?
}


private final class UnsafeSendableBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
private struct CLIResult {
    let status: String
    let message: String
    let data: [String: AnyEncodable]

    static func success(
        status: String = "ok",
        message: String,
        data: [String: AnyEncodable] = [:]
    ) -> CLIResult {
        CLIResult(status: status, message: message, data: data)
    }
}

/// Accepts both the App's synthesized enum JSON
/// (`{"confirmed":{"_0":"..."}}`) and the documented short form
/// (`"confirmed"`). Unknown states and extra associated values are rejected.
private enum CLIConnectionState: Codable {
    case notChecked
    case checking
    case networkUnavailable(String)
    case portUnavailable(String)
    case secureConnectionFailed(String)
    case ippUnavailableOrPathInvalid(String)
    case responseAbnormal(String)
    case modelMissing
    case modelMismatch(String)
    case confirmed(String)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let raw = try? container.decode(String.self) {
            self = try Self.fromShortName(raw)
            return
        }

        let object = try container.decode([String: [String: String]].self)
        guard object.count == 1, let pair = object.first else {
            throw CLIError.invalidArguments("connectionState 结构无效")
        }
        guard pair.value.keys.allSatisfy({ $0 == "_0" }) else {
            throw CLIError.invalidArguments("connectionState 含未知字段")
        }
        let associated = pair.value["_0"]

        switch pair.key {
        case "notChecked":
            guard pair.value.isEmpty else {
                throw CLIError.invalidArguments("connectionState 结构无效")
            }
            self = .notChecked
        case "checking":
            guard pair.value.isEmpty else {
                throw CLIError.invalidArguments("connectionState 结构无效")
            }
            self = .checking
        case "networkUnavailable":
            self = .networkUnavailable(try Self.requiredAssociated(associated, for: pair.key))
        case "portUnavailable":
            self = .portUnavailable(try Self.requiredAssociated(associated, for: pair.key))
        case "secureConnectionFailed":
            self = .secureConnectionFailed(try Self.requiredAssociated(associated, for: pair.key))
        case "ippUnavailableOrPathInvalid":
            self = .ippUnavailableOrPathInvalid(try Self.requiredAssociated(associated, for: pair.key))
        case "responseAbnormal":
            self = .responseAbnormal(try Self.requiredAssociated(associated, for: pair.key))
        case "modelMissing":
            guard pair.value.isEmpty else {
                throw CLIError.invalidArguments("connectionState 结构无效")
            }
            self = .modelMissing
        case "modelMismatch":
            self = .modelMismatch(try Self.requiredAssociated(associated, for: pair.key))
        case "confirmed":
            self = .confirmed(try Self.requiredAssociated(associated, for: pair.key))
        default:
            throw CLIError.invalidArguments("connectionState 未知状态")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(shortName)
    }

    private var shortName: String {
        switch self {
        case .notChecked: return "notChecked"
        case .checking: return "checking"
        case .networkUnavailable: return "networkUnavailable"
        case .portUnavailable: return "portUnavailable"
        case .secureConnectionFailed: return "secureConnectionFailed"
        case .ippUnavailableOrPathInvalid: return "ippUnavailableOrPathInvalid"
        case .responseAbnormal: return "responseAbnormal"
        case .modelMissing: return "modelMissing"
        case .modelMismatch: return "modelMismatch"
        case .confirmed: return "confirmed"
        }
    }

    private static func fromShortName(_ raw: String) throws -> CLIConnectionState {
        switch raw {
        case "notChecked": return .notChecked
        case "checking": return .checking
        case "modelMissing": return .modelMissing
        case "networkUnavailable": return .networkUnavailable("CLI 输入标记网络不可用")
        case "portUnavailable": return .portUnavailable("CLI 输入标记端口不可用")
        case "secureConnectionFailed": return .secureConnectionFailed("CLI 输入标记安全连接失败")
        case "ippUnavailableOrPathInvalid": return .ippUnavailableOrPathInvalid("CLI 输入标记 IPP 不可用或路径无效")
        case "responseAbnormal": return .responseAbnormal("CLI 输入标记 IPP 响应异常")
        case "modelMismatch": return .modelMismatch("CLI 输入标记型号不匹配")
        case "confirmed": return .confirmed("CLI 输入标记型号已确认")
        default: throw CLIError.invalidArguments("connectionState 未知状态")
        }
    }

    private static func requiredAssociated(_ value: String?, for state: String) throws -> String {
        guard let value, !value.isEmpty else {
            throw CLIError.invalidArguments("connectionState.\(state) 缺少说明")
        }
        return value
    }

    var printerConnectionState: PrinterConnectionState {
        switch self {
        case .notChecked: return .notChecked
        case .checking: return .checking
        case .networkUnavailable(let reason): return .networkUnavailable(reason)
        case .portUnavailable(let reason): return .portUnavailable(reason)
        case .secureConnectionFailed(let reason): return .secureConnectionFailed(reason)
        case .ippUnavailableOrPathInvalid(let reason): return .ippUnavailableOrPathInvalid(reason)
        case .responseAbnormal(let reason): return .responseAbnormal(reason)
        case .modelMissing: return .modelMissing
        case .modelMismatch(let model): return .modelMismatch(model)
        case .confirmed(let model): return .confirmed(model)
        }
    }
}

private struct CLIConfigurationInput: Decodable {
    let displayName: String
    let queueName: String
    let deviceURI: String
    let changeToken: String
    let connectionState: CLIConnectionState?
    let printerUUID: UUID?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case displayName
        case queueName
        case deviceURI
        case changeToken
        case connectionState
        case printerUUID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        displayName = try container.decode(String.self, forKey: .displayName)
        queueName = try container.decode(String.self, forKey: .queueName)
        deviceURI = try container.decode(String.self, forKey: .deviceURI)
        changeToken = try container.decode(String.self, forKey: .changeToken)
        connectionState = try container.decodeIfPresent(
            CLIConnectionState.self,
            forKey: .connectionState
        )
        printerUUID = try container.decodeIfPresent(UUID.self, forKey: .printerUUID)
        try validate()
    }

    static func decodeStrict(from jsonData: Data) throws -> CLIConfigurationInput {
        _ = try decodeStrictDictionary(
            from: jsonData,
            allowedKeys: CodingKeys.allCases.map(\.rawValue),
            context: "配置"
        )
        do {
            return try JSONDecoder().decode(CLIConfigurationInput.self, from: jsonData)
        } catch let error as CLIError {
            throw error
        } catch {
            throw CLIError.invalidArguments("配置 JSON 解码失败：\(error.localizedDescription)")
        }
    }

    private func validate() throws {
        guard !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CLIError.invalidArguments("displayName 不能为空")
        }
        guard displayName.count <= PrinterConfiguration.maximumDisplayNameLength else {
            throw CLIError.invalidArguments("displayName 过长")
        }
        guard (try? PrinterConfiguration.validatedQueueName(queueName)) == queueName else {
            throw CLIError.invalidArguments("queueName 不符合 CUPS 命名规则")
        }
        guard let components = URLComponents(string: deviceURI),
              ["ipp", "ipps"].contains(components.scheme?.lowercased() ?? ""),
              components.host != nil,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            throw CLIError.invalidArguments("deviceURI 必须是有效的 ipp/ipps URI")
        }
        guard !changeToken.isEmpty, changeToken.utf8.count <= 1024 else {
            throw CLIError.invalidArguments("changeToken 无效")
        }
    }

    var installConfiguration: InstallConfigurationSnapshot {
        InstallConfigurationSnapshot(
            id: stableID,
            displayName: displayName,
            queueName: queueName,
            deviceURI: deviceURI,
            changeToken: changeToken,
            connectionState: connectionState?.printerConnectionState,
            printerUUID: printerUUID
        )
    }

    private var stableID: UUID {
        var hasher = SHA256()
        hasher.update(data: Data(changeToken.utf8))
        let digest = hasher.finalize()
        let bytes = Array(digest.prefix(16))
        let text = [
            bytes[0..<4], bytes[4..<6], bytes[6..<8], bytes[8..<10], bytes[10..<16]
        ].map {
            $0.map { String(format: "%02x", $0) }.joined()
        }.joined(separator: "-")
        return UUID(uuidString: text) ?? UUID()
    }
}


private struct CLIQueueNameOperation: Decodable {
    let queueName: String

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case queueName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        queueName = try container.decode(String.self, forKey: .queueName)
        guard (try? PrinterConfiguration.validatedQueueName(queueName)) == queueName else {
            throw CLIError.invalidArguments("queueName 不符合 CUPS 命名规则")
        }
    }

    static func decodeStrict(from jsonData: Data) throws -> CLIQueueNameOperation {
        _ = try decodeStrictDictionary(
            from: jsonData,
            allowedKeys: CodingKeys.allCases.map(\.rawValue),
            context: "操作参数"
        )
        do {
            return try JSONDecoder().decode(CLIQueueNameOperation.self, from: jsonData)
        } catch let error as CLIError {
            throw error
        } catch {
            throw CLIError.invalidArguments("操作参数 JSON 解码失败：\(error.localizedDescription)")
        }
    }
}

private struct CLIQueueStateRepairOperation: Decodable {
    let queueName: String
    let operation: String

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case queueName
        case operation
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        queueName = try container.decode(String.self, forKey: .queueName)
        operation = try container.decode(String.self, forKey: .operation)
        guard (try? PrinterConfiguration.validatedQueueName(queueName)) == queueName else {
            throw CLIError.invalidArguments("queueName 不符合 CUPS 命名规则")
        }
        guard QueueStateRepair(rawValue: operation) != nil else {
            throw CLIError.invalidArguments("operation 必须是 enable 或 acceptJobs")
        }
    }

    static func decodeStrict(from jsonData: Data) throws -> CLIQueueStateRepairOperation {
        _ = try decodeStrictDictionary(
            from: jsonData,
            allowedKeys: CodingKeys.allCases.map(\.rawValue),
            context: "操作参数"
        )
        do {
            return try JSONDecoder().decode(CLIQueueStateRepairOperation.self, from: jsonData)
        } catch let error as CLIError {
            throw error
        } catch {
            throw CLIError.invalidArguments("操作参数 JSON 解码失败：\(error.localizedDescription)")
        }
    }

    var repair: QueueStateRepair {
        QueueStateRepair(rawValue: operation)!
    }
}

private struct CLIQueueAddressChange: Decodable {
    let queueName: String
    let oldURI: String
    let newURI: String
    let printerUUID: UUID

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case queueName
        case oldURI
        case newURI
        case printerUUID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        queueName = try container.decode(String.self, forKey: .queueName)
        oldURI = try container.decode(String.self, forKey: .oldURI)
        newURI = try container.decode(String.self, forKey: .newURI)
        printerUUID = try container.decode(UUID.self, forKey: .printerUUID)
        guard (try? PrinterConfiguration.validatedQueueName(queueName)) == queueName else {
            throw CLIError.invalidArguments("queueName 不符合 CUPS 命名规则")
        }
        _ = try validateDeviceURI(oldURI, field: "oldURI")
        _ = try validateDeviceURI(newURI, field: "newURI")
        guard oldURI != newURI else {
            throw CLIError.invalidArguments("newURI 必须与 oldURI 不同")
        }
    }

    static func decodeStrict(from jsonData: Data) throws -> CLIQueueAddressChange {
        _ = try decodeStrictDictionary(
            from: jsonData,
            allowedKeys: CodingKeys.allCases.map(\.rawValue),
            context: "操作参数"
        )
        do {
            return try JSONDecoder().decode(CLIQueueAddressChange.self, from: jsonData)
        } catch let error as CLIError {
            throw error
        } catch {
            throw CLIError.invalidArguments("操作参数 JSON 解码失败：\(error.localizedDescription)")
        }
    }

    var change: QueueAddressChange {
        QueueAddressChange(
            queueName: queueName,
            oldURI: oldURI,
            newURI: newURI,
            printerUUID: printerUUID
        )
    }
}

private func validateDeviceURI(_ raw: String, field: String) throws -> String {
    guard let components = URLComponents(string: raw),
          ["ipp", "ipps"].contains(components.scheme?.lowercased() ?? ""),
          components.host != nil,
          components.user == nil,
          components.password == nil,
          components.query == nil,
          components.fragment == nil else {
        throw CLIError.invalidArguments("\(field) 必须是有效的 ipp/ipps URI")
    }
    return raw
}

private func decodeStrictDictionary(
    from jsonData: Data,
    allowedKeys: [String],
    context: String
) throws -> [String: Any] {
    let object: Any
    do {
        object = try JSONSerialization.jsonObject(with: jsonData, options: [.fragmentsAllowed])
    } catch {
        throw CLIError.invalidArguments("\(context)不是有效 JSON")
    }
    guard let dictionary = object as? [String: Any] else {
        throw CLIError.invalidArguments("\(context) JSON 顶层必须是对象")
    }
    guard Set(dictionary.keys).isSubset(of: Set(allowedKeys)) else {
        throw CLIError.invalidArguments("\(context) JSON 含未知字段")
    }
    return dictionary
}


private struct ParsedOptions {
    let configurationBase64: String?
    let operationBase64: String?
    let resourceRoot: URL?
}

private enum CLICommand: String, CaseIterable {
    case version
    case diagnose
    case preflight
    case applyInstall = "apply-install"
    case repairFilter = "repair-filter"
    case upgradeFilter = "upgrade-filter"
    case restorePPD = "restore-ppd"
    case updateAddress = "update-address"
    case removeQueue = "remove-queue"
    case repairQueueState = "repair-queue-state"
    case removeFilter = "remove-filter"
    case uninstall

    var requiresRoot: Bool {
        switch self {
        case .version, .diagnose, .preflight:
            return false
        case .applyInstall, .repairFilter, .upgradeFilter, .restorePPD,
             .updateAddress, .removeQueue, .repairQueueState, .removeFilter, .uninstall:
            return true
        }
    }

    var isReadOnly: Bool { !requiresRoot }

    static var availableNames: String {
        allCases.map(\.rawValue).joined(separator: ",")
    }
}

private func parseOptions(_ arguments: [String]) throws -> ParsedOptions {
    var configuration: String?
    var operation: String?
    var resourceRoot: URL?
    var index = 0

    while index < arguments.count {
        let argument = arguments[index]
        switch argument {
        case "--configuration-json-base64":
            guard configuration == nil else {
                throw CLIError.invalidArguments("参数重复：\(argument)")
            }
            index += 1
            guard index < arguments.count, !arguments[index].hasPrefix("--") else {
                throw CLIError.invalidArguments("缺少参数值：\(argument)")
            }
            configuration = arguments[index]
        case "--operation-json-base64":
            guard operation == nil else {
                throw CLIError.invalidArguments("参数重复：\(argument)")
            }
            index += 1
            guard index < arguments.count, !arguments[index].hasPrefix("--") else {
                throw CLIError.invalidArguments("缺少参数值：\(argument)")
            }
            operation = arguments[index]
        case "--resource-root":
            guard resourceRoot == nil else {
                throw CLIError.invalidArguments("参数重复：\(argument)")
            }
            index += 1
            guard index < arguments.count, !arguments[index].hasPrefix("--") else {
                throw CLIError.invalidArguments("缺少参数值：\(argument)")
            }
            resourceRoot = try validateResourceRoot(arguments[index])
        default:
            throw CLIError.invalidArguments("未知参数：\(argument)")
        }
        index += 1
    }

    return ParsedOptions(
        configurationBase64: configuration,
        operationBase64: operation,
        resourceRoot: resourceRoot
    )
}

private func validateResourceRoot(_ rawPath: String) throws -> URL {
    guard rawPath.hasPrefix("/") else {
        throw CLIError.invalidArguments("--resource-root 必须是绝对路径")
    }

    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: rawPath, isDirectory: &isDirectory),
          isDirectory.boolValue else {
        throw CLIError.invalidArguments("--resource-root 必须是已存在的目录")
    }

    // Root writes must only load resources from the managed install tree.
    // Resolve symlinks first so a link under the install root cannot point the
    // root process at an arbitrary directory outside it.
    let managedRoot = managedInstallRoot
    let resolvedPath = URL(fileURLWithPath: rawPath, isDirectory: true)
        .standardizedFileURL
        .resolvingSymlinksInPath()
        .path
    guard resolvedPath == managedRoot || resolvedPath.hasPrefix(managedRoot + "/") else {
        throw CLIError.invalidArguments("--resource-root 只能指向受管安装目录 \(managedRoot)")
    }
    return URL(fileURLWithPath: resolvedPath, isDirectory: true)
}

private func decodeBase64JSON(_ base64: String, fieldName: String) throws -> Data {
    guard let data = Data(base64Encoded: base64, options: []),
          let text = String(data: data, encoding: .utf8),
          !text.isEmpty else {
        throw CLIError.invalidArguments("\(fieldName) 不是有效 Base64 UTF-8 JSON")
    }
    return data
}

private func decodeConfiguration(_ base64: String) throws -> InstallConfigurationSnapshot {
    let data = try decodeBase64JSON(base64, fieldName: "配置")
    return try CLIConfigurationInput.decodeStrict(from: data).installConfiguration
}

private func decodeOperationJSON(_ base64: String) throws -> Data {
    try decodeBase64JSON(base64, fieldName: "操作参数")
}

private func makeGateReport() -> InstallExecutionGateReport {
    let recovery = DriverInstallRecoveryAuditor.audit()
    let recoveryReport = recovery.executionGateReport
    return InstallExecutionGateReport(
        generatedAt: Date(),
        canExecute: recoveryReport.canExecute,
        status: recoveryReport.canExecute ? .readyForQueueConfiguration : .blockedRecoveryProtectionIncomplete,
        reason: recoveryReport.canExecute
            ? "可以配置打印队列，并在预检通过后安装、恢复或升级过滤器。"
            : "请检查安装恢复状态。",
        recoveryReport: recoveryReport,
        supportsFirstInstall: true,
        supportsFilterRepair: true,
        supportsFilterUpgrade: true
    )
}

private func ensureRoot(for command: CLICommand) throws {
    guard command.isReadOnly || geteuid() == 0 else {
        throw CLIError.requiresRoot("\(command.rawValue) 需要 root 权限；请通过 macOS 管理员授权执行固定 CLI。")
    }
}

private func makeSnapshot(
    configuration: InstallConfigurationSnapshot,
    resourceRoot: URL?,
    gateReportProvider: @escaping () -> InstallExecutionGateReport
) -> DetectionSnapshot {
    var dependencies = DetectionDependencies()
    if let resourceRoot {
        dependencies.resourceRootProvider = { resourceRoot }
    }
    return DetectionSnapshotService.detect(
        configuration: configuration,
        dependencies: dependencies,
        gateReportProvider: gateReportProvider
    )
}

private func readOnlyGateReport() -> InstallExecutionGateReport {
    InstallExecutionGateReport(
        generatedAt: Date(),
        canExecute: false,
        status: .blockedRecoveryProtectionIncomplete,
        reason: "只读命令不产出执行许可",
        recoveryReport: nil,
        supportsFirstInstall: false,
        supportsFilterRepair: false,
        supportsFilterUpgrade: false
    )
}

private func encodeReport<T: Encodable>(_ report: T) throws -> String {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(report).base64EncodedString()
}


private func runDiagnose(
    configuration: InstallConfigurationSnapshot,
    resourceRoot: URL?
) throws -> CLIResult {
    let snapshot = makeSnapshot(configuration: configuration, resourceRoot: resourceRoot, gateReportProvider: readOnlyGateReport)
    var report = DriverDiagnostics.run(configuration: configuration, snapshot: snapshot)
    report.canRestoreMissingPPD = ManagedQueueRecord.canRestoreMissingPPD(
        configuration.queueName,
        expectedURI: configuration.deviceURI,
        printerUUID: configuration.printerUUID,
        resourceRootProvider: resourceRootProvider(resourceRoot)
    )
    return CLIResult.success(
        status: "diagnostic_report",
        message: "只读诊断已完成；未修改系统",
        data: [
            "readOnly": AnyEncodable(true),
            "canExecute": AnyEncodable(false),
            "configurationChangeToken": AnyEncodable(configuration.changeToken),
            "reportJSONBase64": AnyEncodable(try encodeReport(report))
        ]
    )
}

private func runPreflight(
    configuration: InstallConfigurationSnapshot,
    resourceRoot: URL?
) throws -> CLIResult {
    let snapshot = makeSnapshot(configuration: configuration, resourceRoot: resourceRoot, gateReportProvider: readOnlyGateReport)
    let report = DriverInstallPreflight.run(
        configuration: configuration,
        snapshot: snapshot
    )

    let planValue: AnyEncodable
    if let plan = report.plan {
        planValue = AnyEncodable(try encodeReport(plan))
    } else {
        planValue = AnyEncodable(NSNull())
    }

    return CLIResult.success(
        status: "preflight_report",
        message: "只读预检已完成；不授予执行权限",
        data: [
            "readOnly": AnyEncodable(true),
            "canProceed": AnyEncodable(report.canProceed),
            "plan": planValue,
            "configurationChangeToken": AnyEncodable(configuration.changeToken),
            "reportJSONBase64": AnyEncodable(try encodeReport(report))
        ]
    )
}

private func verifyMissingFilterEnvironment(
    _ plan: InstallPlan,
    configuration: InstallConfigurationSnapshot,
    resourceRoot: URL?
) throws {
    let snapshot = makeSnapshot(configuration: configuration, resourceRoot: resourceRoot, gateReportProvider: makeGateReport)
    guard snapshot.canProducePlan, !snapshot.systemFilter.exists else {
        throw CLIError.invalidArguments("安装条件已变化，请重新预检。")
    }
    try DriverInstallAtomicInstaller.verifyTargetAbsent()
    try CUPSQueueConfigurator.verifyPlannedQueues(plan.actions, runner: CUPSQueueConfigurator.processRunner())
    if let queue = plan.actions.first(where: { $0.kind == .preserveExistingQueue })?.queueConfiguration {
        guard let ppdSourcePath = queue.ppdSourcePath else {
            throw CLIError.invalidArguments("计划缺少受管 PPD 路径。")
        }
        try CUPSQueueConfigurator.verifyInstalledPPDConfiguration(queueName: queue.queueName, expectedPath: ppdSourcePath)
    }
}

private func verifyUpgradeEnvironment(
    _ plan: InstallPlan,
    configuration: InstallConfigurationSnapshot,
    resourceRoot: URL?
) throws {
    let snapshot = makeSnapshot(configuration: configuration, resourceRoot: resourceRoot, gateReportProvider: makeGateReport)
    let original = plan.actions.first(where: { $0.kind == .replaceFilter })?.existingFileIdentity
    guard let original,
          original == snapshot.systemFilterIdentity,
          DriverInstallPreflight.canPlanUpgrade(in: snapshot, configuration: configuration),
          let bundledPPD = CUPSQueueConfigurator.cliDerivedPPDPath(resourceRootProvider: resourceRootProvider(resourceRoot)) else {
        throw CLIError.invalidArguments("升级条件已变化，请重新预检。")
    }
    try CUPSQueueConfigurator.verifyInstalledPPDConfiguration(
        queueName: configuration.queueName,
        expectedPath: bundledPPD
    )
}

private func resourceRootProvider(_ resourceRoot: URL?) -> () -> URL? {
    if let resourceRoot {
        return { resourceRoot }
    }
    return { AppResourceLocator.locateDriverRoot(preferPKG: true) }
}

private func freshPlan(
    for command: CLICommand,
    configuration: InstallConfigurationSnapshot,
    resourceRoot: URL?
) throws -> InstallPlan {
    let snapshot = makeSnapshot(configuration: configuration, resourceRoot: resourceRoot, gateReportProvider: makeGateReport)
    let report = DriverInstallPreflight.run(configuration: configuration, snapshot: snapshot)
    guard let plan = report.plan, report.canProceed else {
        throw CLIError.invalidArguments(
            "当前状态未通过预检：\(report.blockingSummary)。"
        )
    }
    guard plan.matches(configuration: configuration) else {
        throw CLIError.invalidArguments("配置快照已变化，请重新预检。")
    }

    switch command {
    case .applyInstall:
        guard plan.installsFilterAndCreatesQueue || plan.keepsFilterForQueueConfiguration else {
            throw CLIError.invalidArguments("当前计划不在 apply-install 允许范围内。")
        }
    case .repairFilter:
        guard plan.restoresFilterForExistingQueue else {
            throw CLIError.invalidArguments("当前计划不在 repair-filter 允许范围内。")
        }
    case .upgradeFilter:
        guard plan.upgradesFilterForExistingQueue else {
            throw CLIError.invalidArguments("当前计划不在 upgrade-filter 允许范围内。")
        }
    default:
        throw CLIError.invalidArguments("命令 \(command.rawValue) 不使用安装计划。")
    }
    return plan
}

private func executePlanCommand(
    command: CLICommand,
    configuration: InstallConfigurationSnapshot,
    resourceRoot: URL?
) throws -> CLIResult {
    let plan = try freshPlan(for: command, configuration: configuration, resourceRoot: resourceRoot)
    let gate = makeGateReport()
    guard gate.allows(plan) else {
        throw CLIError.invalidArguments("执行被安全门禁阻止：\(gate.reason)")
    }

    let registry = InstallPlanRegistry()
    try registry.store(plan)

    let coordinator = DriverInstallTransactionCoordinator(
        registry: registry,
        executor: DriverInstallExecutor(
            registry: registry,
            resourceRootProvider: resourceRootProvider(resourceRoot)
        ),
        recoveryReportProvider: {
            DriverInstallRecoveryAuditor.audit().executionGateReport
        },
        queueRunner: CUPSQueueConfigurator.processRunner(),
        journal: DriverInstallTransactionJournal.shared,
        verifyUpgradeEnvironment: { plan, configuration in
            guard let configuration else {
                throw DriverInstallTransactionError.targetStateDoesNotMatchPlan
            }
            try verifyUpgradeEnvironment(plan, configuration: configuration, resourceRoot: resourceRoot)
        }
    )

    if plan.installsMissingFilter {
        try verifyMissingFilterEnvironment(plan, configuration: configuration, resourceRoot: resourceRoot)
    }

    let result = try coordinator.execute(planID: plan.id, configuration: configuration)

    // Best-effort ownership recording for upgrade.
    var ownershipWarning: String?
    if plan.upgradesFilterForExistingQueue,
       let original = plan.actions.first(where: { $0.kind == .replaceFilter })?.existingFileIdentity,
       let installed = result.installed {
        do {
            guard try ManagedQueueRecord.updateFilterOwnership(from: original, to: installed) else {
                throw CUPSQueueConfiguratorError.installedPPDMismatch
            }
        } catch {
            ownershipWarning = "无法更新过滤器卸载记录，请检查诊断。"
        }
    }

    let verification = postInstallVerification(plan: plan, configuration: configuration, resourceRoot: resourceRoot)
    let message: String
    switch command {
    case .applyInstall:
        if plan.installsFilterAndCreatesQueue {
            message = "驱动和打印队列安装已完成。"
        } else if plan.restoresFilterForExistingQueue {
            message = "打印过滤器已恢复。"
        } else {
            message = "安装计划已执行。"
        }
    case .repairFilter:
        message = "打印过滤器已恢复。"
    case .upgradeFilter:
        message = "打印过滤器已升级。"
    default:
        message = "写入操作已完成。"
    }

    var data: [String: AnyEncodable] = [
        "readOnly": AnyEncodable(false),
        "configurationChangeToken": AnyEncodable(configuration.changeToken),
        "executionStatus": AnyEncodable(result.status.rawValue),
        "reportJSONBase64": AnyEncodable(try encodeReport(verification))
    ]
    if let ownershipWarning {
        data["warning"] = AnyEncodable(ownershipWarning)
    }
    return CLIResult.success(status: result.status.rawValue, message: message, data: data)
}

private func postInstallVerification(
    plan: InstallPlan,
    configuration: InstallConfigurationSnapshot,
    resourceRoot: URL?
) -> PostInstallVerificationReport {
    PostInstallVerifier.verify(
        plan: plan,
        configuration: configuration,
        runner: CUPSQueueConfigurator.processRunner(),
        hashProvider: DriverResourceIntegrity.sha256(of:),
        checkPPDSettings: { queueName -> Bool? in
            guard let resource = CUPSQueueConfigurator.cliDerivedPPDPath(resourceRootProvider: resourceRootProvider(resourceRoot)),
                  let expected = try? String(contentsOfFile: resource, encoding: .isoLatin1),
                  let actual = try? String(contentsOf: CUPSQueueConfigurator.installedPPDURL(queueName: queueName), encoding: .isoLatin1) else {
                return nil
            }
            return CUPSQueueConfigurator.installedPPDMatches(actual, expected: expected)
        }
    )
}


private func runRestorePPD(configuration: InstallConfigurationSnapshot, resourceRoot: URL?) throws -> CLIResult {
    let gate = makeGateReport()
    guard gate.canExecute else {
        throw CLIError.invalidArguments("执行被安全门禁阻止：\(gate.reason)")
    }
    try ManagedQueueRecord.restoreMissingPPD(
        configuration.queueName,
        expectedURI: configuration.deviceURI,
        printerUUID: configuration.printerUUID,
        resourceRootProvider: resourceRootProvider(resourceRoot)
    )
    let snapshot = makeSnapshot(configuration: configuration, resourceRoot: resourceRoot, gateReportProvider: makeGateReport)
    let report = DriverDiagnostics.run(configuration: configuration, snapshot: snapshot)
    return CLIResult.success(
        status: "restored",
        message: "已恢复受管队列的 PPD。",
        data: [
            "readOnly": AnyEncodable(false),
            "configurationChangeToken": AnyEncodable(configuration.changeToken),
            "reportJSONBase64": AnyEncodable(try encodeReport(report))
        ]
    )
}

private final class SendableSemaphore: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func wait(timeout: DispatchTime = .distantFuture) -> DispatchTimeoutResult {
        semaphore.wait(timeout: timeout)
    }
    func signal() { semaphore.signal() }
}

private func runUpdateAddress(_ change: QueueAddressChange) throws -> CLIResult {
    let gate = makeGateReport()
    guard gate.canExecute else {
        throw CLIError.invalidArguments("执行被安全门禁阻止：\(gate.reason)")
    }
    guard let endpoint = try? ManualPrinterEndpoint.fromAdvancedURI(change.newURI),
          let record = ManagedQueueRecord.load(change.queueName),
          record.printerUUID == change.printerUUID else {
        throw CLIError.invalidArguments("无法确认队列归属或目标地址。")
    }

    let resultError = UnsafeSendableBox<Error?>(nil)
    let done = SendableSemaphore()
    Task.detached {
        defer { done.signal() }
        do {
            let attributes = try await IPPPrinterClient.query(
                hostName: endpoint.hostName,
                port: endpoint.port,
                resourcePath: endpoint.resourcePath,
                isSecure: endpoint.isSecure
            )
            guard let model = attributes.makeAndModel,
                  IPPProtocolCodec.isTargetModel(model),
                  let uuid = attributes.printerUUID,
                  uuid == change.printerUUID else {
                throw CLIError.invalidArguments("目标地址未通过打印机身份确认。")
            }
            try ManagedQueueRecord.updateAddress(change, confirmedUUID: uuid)
        } catch {
            resultError.value = error
        }
    }
    let waitResult = done.wait(timeout: .now() + 30)
    if waitResult == .timedOut {
        throw CLIError.invalidArguments("更新队列地址超时；请检查网络后重试。")
    }
    if let error = resultError.value { throw error }

    return CLIResult.success(
        status: "updated",
        message: "已更新受管队列地址。",
        data: ["readOnly": AnyEncodable(false), "queueName": AnyEncodable(change.queueName)]
    )
}

private func runRemoveQueue(_ queueName: String) throws -> CLIResult {
    let gate = makeGateReport()
    guard gate.canExecute else {
        throw CLIError.invalidArguments("执行被安全门禁阻止：\(gate.reason)")
    }
    try ManagedQueueRecord.removeManagedQueue(queueName)
    return CLIResult.success(
        status: "removed",
        message: "已移除受管打印队列。",
        data: ["readOnly": AnyEncodable(false), "queueName": AnyEncodable(queueName)]
    )
}

private func runRepairQueueState(_ queueName: String, operation: QueueStateRepair) throws -> CLIResult {
    let gate = makeGateReport()
    guard gate.canExecute else {
        throw CLIError.invalidArguments("执行被安全门禁阻止：\(gate.reason)")
    }
    try ManagedQueueRecord.repairQueueState(queueName, operation: operation)
    return CLIResult.success(
        status: "repaired",
        message: "已修复受管队列状态。",
        data: [
            "readOnly": AnyEncodable(false),
            "queueName": AnyEncodable(queueName),
            "operation": AnyEncodable(operation.rawValue)
        ]
    )
}

private func runRemoveFilter() throws -> CLIResult {
    let gate = makeGateReport()
    guard gate.canExecute else {
        throw CLIError.invalidArguments("执行被安全门禁阻止：\(gate.reason)")
    }
    guard !ManagedQueueRecord.hasOwnershipRecords() else {
        throw CLIError.invalidArguments("存在受管队列记录；请先移除受管队列。")
    }
    let snapshot = DetectionSnapshotService.detect(
        configuration: nil,
        dependencies: DetectionDependencies(),
        gateReportProvider: makeGateReport
    )
    try ManagedQueueRecord.removeOwnedFilter(in: snapshot)
    return CLIResult.success(
        status: "removed",
        message: "已移除受本工具拥有的过滤器。",
        data: ["readOnly": AnyEncodable(false)]
    )
}

private func runUninstall() throws -> CLIResult {
    let gate = makeGateReport()
    guard gate.canExecute else {
        throw CLIError.invalidArguments("执行被安全门禁阻止：\(gate.reason)")
    }

    var warnings: [String] = []
    let fm = FileManager.default
    let recordDir = "/private/var/db/com.Manager.HPLaser102wDriver.queues"
    let filterPath = DriverResourceIntegrity.expectedFilterInstallPath
    let installDir = managedInstallRoot
    let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path

    // 1) Remove queues owned by this tool. Best-effort per queue so one stuck
    // queue does not prevent removing other owned components; failures are reported.
    let queueFiles = (try? fm.contentsOfDirectory(atPath: recordDir)) ?? []
    for file in queueFiles where file.hasSuffix(".json") {
        let name = String(file.dropLast(5))
        guard (try? PrinterConfiguration.validatedQueueName(name)) == name else { continue }
        guard ManagedQueueRecord.load(name) != nil else { continue }
        do {
            try ManagedQueueRecord.removeManagedQueue(name)
        } catch {
            warnings.append("未能移除受管队列 \(name)：\(error.localizedDescription)")
        }
    }

    // 2) Remove owned filter. Prefer the ownership-record path; fall back to
    // hash-verified removal only when no managed queue records remain and no
    // queue depends on the filter path.
    let hasOwnershipRecords = ManagedQueueRecord.hasOwnershipRecords()
    if !hasOwnershipRecords {
        if ManagedQueueRecord.hasInstalledFilterRecord() {
            let snapshot = DetectionSnapshotService.detect(
                configuration: nil,
                dependencies: DetectionDependencies(),
                gateReportProvider: makeGateReport
            )
            do {
                try ManagedQueueRecord.removeOwnedFilter(in: snapshot)
            } catch {
                warnings.append("未能移除受管过滤器记录：\(error.localizedDescription)")
            }
        }
        // Fallback: if the filter still exists with our expected hash and no
        // ownership records remain, remove it only after confirming no queue
        // declares dependency on that exact filter path.
        if fm.fileExists(atPath: filterPath),
           DriverResourceIntegrity.sha256(of: URL(fileURLWithPath: filterPath)) == DriverResourceIntegrity.expectedFilterSHA256 {
            let snapshot = DetectionSnapshotService.detect(
                configuration: nil,
                dependencies: DetectionDependencies(),
                gateReportProvider: makeGateReport
            )
            if snapshot.queueEnumeration == .success,
               snapshot.allQueues.allSatisfy({ $0.ppdDetails != nil }) {
                let dependents = snapshot.allQueues.filter {
                    $0.ppdDetails?.filterPaths.contains(filterPath) == true
                }.map(\.queueName).sorted()
                if dependents.isEmpty {
                    do {
                        try fm.removeItem(atPath: filterPath)
                        let filterRecord = "/private/var/db/com.Manager.HPLaser102wDriver.queues/.installed-filter.json"
                        if fm.fileExists(atPath: filterRecord) {
                            try? fm.removeItem(atPath: filterRecord)
                        }
                    } catch {
                        warnings.append("未能移除过滤器 \(filterPath)：\(error.localizedDescription)")
                    }
                } else {
                    warnings.append("过滤器仍被队列使用，未移除：\(dependents.joined(separator: ", "))")
                }
            } else {
                warnings.append("无法确认队列枚举状态；为安全起见保留过滤器 \(filterPath)。")
            }
        }
    } else {
        warnings.append("仍存在受管队列记录或记录目录状态不明确；已跳过过滤器移除。")
    }

    // 3) Remove PKG install dir contents except the running binary. The CLI
    // cannot delete itself while it is executing, so a short-lived root helper
    // removes the verified binary after this process exits.
    var deferredCLIRemoval = false
    if fm.fileExists(atPath: installDir) {
        if let children = try? fm.contentsOfDirectory(atPath: installDir) {
            for child in children {
                let path = (installDir as NSString).appendingPathComponent(child)
                if selfPath.hasPrefix(path + "/") || selfPath == path { continue }
                do { try fm.removeItem(atPath: path) } catch {
                    warnings.append("未能移除 \(path)：\(error.localizedDescription)")
                }
            }
        }
        if let remaining = try? fm.contentsOfDirectory(atPath: installDir) {
            if remaining.isEmpty {
                try? fm.removeItem(atPath: installDir)
            } else if remaining == ["bin"],
                      let binChildren = try? fm.contentsOfDirectory(
                          atPath: (installDir as NSString).appendingPathComponent("bin")
                      ),
                      binChildren == ["hp102wctl"],
                      selfPath == (installDir as NSString).appendingPathComponent("bin/hp102wctl") {
                do {
                    try scheduleCLIUninstallFinalizer(cliPath: selfPath)
                    deferredCLIRemoval = true
                } catch {
                    warnings.append("卸载已完成；CLI 收尾清理未能启动：\(error.localizedDescription)")
                }
            } else {
                warnings.append("安装目录仍包含未能移除的文件：\(installDir)")
            }
        }
    }

    var data: [String: AnyEncodable] = [
        "readOnly": AnyEncodable(false),
        "cliRemovalDeferred": AnyEncodable(deferredCLIRemoval)
    ]
    if !warnings.isEmpty {
        data["warnings"] = AnyEncodable(warnings)
        return CLIResult.success(
            status: "uninstalled_with_warnings",
            message: "已移除部分受管组件；部分项目需要人工检查。",
            data: data
        )
    }
    return CLIResult.success(
        status: "uninstalled",
        message: deferredCLIRemoval
            ? "已移除受管组件。CLI 会在本次卸载结束后自动清理；应用本体和用户偏好未删除。"
            : "已移除受管组件。应用本体和用户偏好未删除。",
        data: data
    )
}

private func scheduleCLIUninstallFinalizer(cliPath: String) throws {
    guard let hash = DriverResourceIntegrity.sha256(of: URL(fileURLWithPath: cliPath)) else {
        throw CLIError.invalidArguments("无法读取固定 CLI 摘要，拒绝安排清理。")
    }
    try CLIUninstallFinalizer.schedule(
        cliPath: cliPath,
        expectedSHA256: hash,
        parentPID: getpid()
    )
}


private func execute(commandName: String, arguments: [String]) throws -> CLIResult {
    guard let command = CLICommand(rawValue: commandName) else {
        throw CLIError.unknownCommand(commandName)
    }

    try ensureRoot(for: command)
    if command == .version, !arguments.isEmpty {
        throw CLIError.invalidArguments("version 不接受参数")
    }
    let options = try parseOptions(arguments)

    switch command {
    case .version:
        guard options.configurationBase64 == nil, options.operationBase64 == nil, options.resourceRoot == nil else {
            throw CLIError.invalidArguments("version 不接受参数")
        }
        return CLIResult.success(
            message: "hp102wctl is available",
            data: [
                "cliVersion": AnyEncodable("1.0.0"),
                "architecture": AnyEncodable("arm64"),
                "requiresRoot": AnyEncodable(false),
                "readOnlyCommands": AnyEncodable(["version", "diagnose", "preflight"]),
                "writeCommands": AnyEncodable([
                    "apply-install", "repair-filter", "upgrade-filter", "restore-ppd",
                    "update-address", "remove-queue", "repair-queue-state", "remove-filter", "uninstall"
                ])
            ]
        )

    case .diagnose, .preflight:
        guard options.operationBase64 == nil else {
            throw CLIError.invalidArguments("\(command.rawValue) 不接受 --operation-json-base64")
        }
        guard let configurationBase64 = options.configurationBase64 else {
            throw CLIError.invalidArguments("缺少 --configuration-json-base64")
        }
        let configuration = try decodeConfiguration(configurationBase64)
        if command == .diagnose {
            return try runDiagnose(configuration: configuration, resourceRoot: options.resourceRoot)
        }
        return try runPreflight(configuration: configuration, resourceRoot: options.resourceRoot)

    case .applyInstall, .repairFilter, .upgradeFilter, .restorePPD:
        guard options.operationBase64 == nil else {
            throw CLIError.invalidArguments("\(command.rawValue) 不接受 --operation-json-base64")
        }
        guard let configurationBase64 = options.configurationBase64 else {
            throw CLIError.invalidArguments("缺少 --configuration-json-base64")
        }
        let configuration = try decodeConfiguration(configurationBase64)
        if command == .restorePPD {
            return try runRestorePPD(configuration: configuration, resourceRoot: options.resourceRoot)
        }
        return try executePlanCommand(command: command, configuration: configuration, resourceRoot: options.resourceRoot)

    case .updateAddress:
        guard options.configurationBase64 == nil, options.resourceRoot == nil else {
            throw CLIError.invalidArguments("update-address 仅接受 --operation-json-base64")
        }
        guard let operationBase64 = options.operationBase64 else {
            throw CLIError.invalidArguments("缺少 --operation-json-base64")
        }
        let op = try CLIQueueAddressChange.decodeStrict(from: try decodeOperationJSON(operationBase64))
        return try runUpdateAddress(op.change)

    case .removeQueue:
        guard options.configurationBase64 == nil, options.resourceRoot == nil else {
            throw CLIError.invalidArguments("remove-queue 仅接受 --operation-json-base64")
        }
        guard let operationBase64 = options.operationBase64 else {
            throw CLIError.invalidArguments("缺少 --operation-json-base64")
        }
        let op = try CLIQueueNameOperation.decodeStrict(from: try decodeOperationJSON(operationBase64))
        return try runRemoveQueue(op.queueName)

    case .repairQueueState:
        guard options.configurationBase64 == nil, options.resourceRoot == nil else {
            throw CLIError.invalidArguments("repair-queue-state 仅接受 --operation-json-base64")
        }
        guard let operationBase64 = options.operationBase64 else {
            throw CLIError.invalidArguments("缺少 --operation-json-base64")
        }
        let op = try CLIQueueStateRepairOperation.decodeStrict(from: try decodeOperationJSON(operationBase64))
        return try runRepairQueueState(op.queueName, operation: op.repair)

    case .removeFilter, .uninstall:
        guard options.configurationBase64 == nil, options.operationBase64 == nil, options.resourceRoot == nil else {
            throw CLIError.invalidArguments("\(command.rawValue) 不接受参数")
        }
        return command == .removeFilter ? try runRemoveFilter() : try runUninstall()
    }
}

private func emit(
    command: String,
    result: CLIResult?,
    error: Error?,
    exitCode: Int32
) {
    let response: CLIResponse
    if let result {
        response = CLIResponse(
            command: command,
            ok: true,
            effectiveUID: Int(geteuid()),
            realUID: Int(getuid()),
            status: result.status,
            message: result.message,
            data: result.data,
            error: nil
        )
    } else {
        let status: String
        if case .unknownCommand = (error as? CLIError) {
            status = "unknown_command"
        } else if case .requiresRoot = (error as? CLIError) {
            status = "requires_root"
        } else {
            status = "error"
        }
        let message = error?.localizedDescription ?? "未知错误"
        let detail = error.map { String(describing: $0) } ?? "unknown error"
        var data: [String: AnyEncodable] = [:]
        if case .unknownCommand = (error as? CLIError) {
            data["availableCommands"] = AnyEncodable(CLICommand.availableNames)
        }
        response = CLIResponse(
            command: command,
            ok: false,
            effectiveUID: Int(geteuid()),
            realUID: Int(getuid()),
            status: status,
            message: message,
            data: data,
            error: detail
        )
    }

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    if let data = try? encoder.encode(response),
       let text = String(data: data, encoding: .utf8) {
        print(text)
    } else {
        print(#"{"command":"unknown","ok":false,"status":"error","message":"无法编码响应","data":{},"error":"encoding failed"}"#)
    }
    exit(exitCode)
}

@main
private enum HP102WCTLMain {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let commandName = arguments.first ?? ""
        let commandArguments = Array(arguments.dropFirst())

        do {
            guard !commandName.isEmpty else {
                throw CLIError.invalidArguments("缺少子命令；可用命令：\(CLICommand.availableNames)")
            }
            let result = try execute(commandName: commandName, arguments: commandArguments)
            emit(command: commandName, result: result, error: nil, exitCode: 0)
        } catch let error as CLIError {
            // `emit` exits, so pick a single exit code here instead of emitting
            // twice; the second call would be unreachable.
            if case .unknownCommand = error {
                emit(command: commandName, result: nil, error: error, exitCode: 2)
            } else {
                emit(command: commandName, result: nil, error: error, exitCode: 1)
            }
        } catch {
            emit(command: commandName, result: nil, error: error, exitCode: 1)
        }
    }
}
