import Foundation

struct HP102WCTLInvocation: Sendable, Equatable {
    let command: HP102WCTLCommand
    let arguments: [String]
    let requiresAuthorization: Bool

    init(command: HP102WCTLCommand, arguments: [String], requiresAuthorization: Bool? = nil) {
        self.command = command
        self.arguments = arguments
        self.requiresAuthorization = requiresAuthorization ?? command.requiresRoot
    }

    var argv: [String] {
        [command.rawValue] + arguments
    }
}

struct HP102WCTLCommandResult: Sendable, Equatable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

struct HP102WCTLResponseEnvelope: Decodable, Sendable {
    let command: String
    let ok: Bool
    let effectiveUID: Int?
    let realUID: Int?
    let status: String
    let message: String
    let data: [String: JSONValue]?
    let error: String?
}

enum JSONValue: Decodable, Sendable, Equatable {
    case string(String)
    case bool(Bool)
    case int(Int)
    case double(Double)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }
}

enum HP102WCTLExecutionError: LocalizedError, Sendable, Equatable {
    case cliNotFound(expectedPath: String)
    case cliNotExecutable(path: String)
    case cliNotRegularFile(path: String)
    case cliOwnershipInvalid(path: String, owner: Int, group: Int)
    case commandRejectedByPolicy(HP102WCTLCommand)
    case authorizationRequired(HP102WCTLCommand)
    case authorizationCancelled
    case authorizationFailed(String)
    case processLaunchFailed(String)
    case invalidUTF8Output
    case invalidJSONResponse(String)
    case commandFailed(command: String, exitCode: Int32, message: String)
    case missingReportPayload(command: String)

    var errorDescription: String? {
        switch self {
        case .cliNotFound(let expectedPath):
            return "未找到固定 CLI：\(expectedPath)。请先安装 HP Laser 102w Driver Manager PKG。"
        case .cliNotExecutable(let path):
            return "固定 CLI 不可执行：\(path)"
        case .cliNotRegularFile(let path):
            return "固定 CLI 不是普通文件：\(path)"
        case .cliOwnershipInvalid(let path, let owner, let group):
            return "固定 CLI 属主不安全：\(path)（uid=\(owner), gid=\(group)，期望 root:wheel）"
        case .commandRejectedByPolicy(let command):
            return "命令 \(command.rawValue) 未被当前阶段允许执行。"
        case .authorizationRequired(let command):
            return "命令 \(command.rawValue) 需要管理员授权，且本次未获得授权。"
        case .authorizationCancelled:
            return "已取消管理员授权。未执行任何系统写入操作。"
        case .authorizationFailed(let message):
            return "管理员授权失败：\(message)"
        case .processLaunchFailed(let message):
            return "无法启动固定 CLI：\(message)"
        case .invalidUTF8Output:
            return "CLI 输出不是有效的 UTF-8 文本。"
        case .invalidJSONResponse(let message):
            return "CLI 返回了无效 JSON：\(message)"
        case .commandFailed(let command, let exitCode, let message):
            return "\(command) 执行失败（退出码 \(exitCode)）：\(message)"
        case .missingReportPayload(let command):
            return "\(command) 返回成功但缺少 reportJSONBase64。"
        }
    }
}
