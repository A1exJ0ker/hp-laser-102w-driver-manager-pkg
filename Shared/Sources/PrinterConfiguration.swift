import Foundation

enum ManualPrinterInputError: LocalizedError, Equatable, Sendable {
    case missingURI
    case unsupportedScheme
    case malformedURI
    case missingHost
    case invalidHost
    case invalidPort
    case invalidResourcePath
    case credentialsNotAllowed
    case queryOrFragmentNotAllowed

    var errorDescription: String? {
        switch self {
        case .missingURI:
            return "请输入完整的打印机 URI。"
        case .unsupportedScheme:
            return "高级 URI 必须以 ipp:// 或 ipps:// 开头。"
        case .malformedURI:
            return "打印机 URI 格式无效，请检查主机、端口和资源路径。"
        case .missingHost:
            return "打印机 URI 缺少主机名或 IP 地址。"
        case .invalidHost:
            return "主机名或 IP 地址无效，请检查后重试。"
        case .invalidPort:
            return "端口必须是 1 到 65535 之间的整数。"
        case .invalidResourcePath:
            return "IPP 资源路径不能包含空白、查询参数或片段。"
        case .credentialsNotAllowed:
            return "打印机 URI 不应包含用户名或密码。"
        case .queryOrFragmentNotAllowed:
            return "打印机 URI 不应包含查询参数或片段。"
        }
    }
}

struct ManualPrinterEndpoint: Codable, Equatable, Sendable {
    let hostName: String
    let port: Int
    let resourcePath: String
    let isSecure: Bool

    var scheme: String {
        isSecure ? "ipps" : "ipp"
    }

    var serviceType: String {
        isSecure ? "_ipps._tcp." : "_ipp._tcp."
    }

    var uriString: String {
        var components = URLComponents()
        components.scheme = scheme
        components.host = hostName
        components.port = port
        components.path = resourcePath
        return components.string ?? "\(scheme)://\(hostName):\(port)\(resourcePath)"
    }

    var identityKey: String {
        "manual|\(scheme)|\(hostName.lowercased())|\(port)|\(resourcePath)"
    }

    static func fromFields(
        hostName: String,
        portText: String,
        resourcePath: String,
        isSecure: Bool
    ) throws -> ManualPrinterEndpoint {
        guard let port = Int(
            portText.trimmingCharacters(in: .whitespacesAndNewlines)
        ), (1...65535).contains(port) else {
            throw ManualPrinterInputError.invalidPort
        }

        return try make(
            hostName: hostName,
            port: port,
            resourcePath: resourcePath,
            isSecure: isSecure
        )
    }

    static func fromAdvancedURI(
        _ rawURI: String
    ) throws -> ManualPrinterEndpoint {
        let trimmedURI = rawURI.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard !trimmedURI.isEmpty else {
            throw ManualPrinterInputError.missingURI
        }

        let normalizedURI = trimmedURI.lowercased()
        guard normalizedURI.hasPrefix("ipp://")
                || normalizedURI.hasPrefix("ipps://") else {
            throw ManualPrinterInputError.unsupportedScheme
        }

        guard let components = URLComponents(string: trimmedURI),
              let rawScheme = components.scheme?.lowercased(),
              ["ipp", "ipps"].contains(rawScheme) else {
            throw ManualPrinterInputError.malformedURI
        }

        guard components.user == nil,
              components.password == nil else {
            throw ManualPrinterInputError.credentialsNotAllowed
        }

        guard components.query == nil,
              components.fragment == nil else {
            throw ManualPrinterInputError.queryOrFragmentNotAllowed
        }

        return try make(
            hostName: components.host ?? "",
            port: components.port ?? 631,
            resourcePath: components.path,
            isSecure: rawScheme == "ipps"
        )
    }

    private static func make(
        hostName: String,
        port: Int,
        resourcePath: String,
        isSecure: Bool
    ) throws -> ManualPrinterEndpoint {
        let host = hostName.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !host.isEmpty else {
            throw ManualPrinterInputError.missingHost
        }

        guard !host.contains("://"),
              !host.contains("/"),
              !host.contains("@"),
              !host.contains("?"),
              !host.contains("#"),
              !host.contains(where: { $0.isWhitespace }) else {
            throw ManualPrinterInputError.invalidHost
        }

        guard (1...65535).contains(port) else {
            throw ManualPrinterInputError.invalidPort
        }

        var path = resourcePath.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        if path.isEmpty {
            path = "/ipp/print"
        } else if !path.hasPrefix("/") {
            path = "/" + path
        }

        guard !path.contains(where: { $0.isWhitespace }),
              !path.contains("?"),
              !path.contains("#") else {
            throw ManualPrinterInputError.invalidResourcePath
        }

        var components = URLComponents()
        components.scheme = isSecure ? "ipps" : "ipp"
        components.host = host
        components.port = port
        components.path = path

        guard components.url?.host != nil else {
            throw ManualPrinterInputError.invalidHost
        }

        return ManualPrinterEndpoint(
            hostName: host,
            port: port,
            resourcePath: path,
            isSecure: isSecure
        )
    }
}

enum PrinterConfigurationError: LocalizedError, Equatable, Sendable {
    case emptyDisplayName
    case displayNameTooLong
    case invalidQueueName
    case queueNameAlreadyUsed

    var errorDescription: String? {
        switch self {
        case .emptyDisplayName:
            return "打印机显示名称不能为空。"
        case .displayNameTooLong:
            return "打印机显示名称不能超过 120 个字符。"
        case .invalidQueueName:
            return "打印队列名称只能包含英文字母、数字、下划线或连字符，且不能以连字符开头。"
        case .queueNameAlreadyUsed:
            return "该打印队列名称已被另一条 App 配置使用。"
        }
    }
}

struct PrinterConfiguration: Codable, Equatable, Identifiable, Sendable {
    static let maximumDisplayNameLength = 120
    static let maximumQueueNameLength = 127

    let id: UUID
    let displayName: String
    let queueName: String
    let endpoint: ManualPrinterEndpoint
    let createdAt: Date
    let updatedAt: Date
    var printerUUID: UUID? = nil

    var deviceURI: String {
        endpoint.uriString
    }

    func refersToSamePrinter(as other: PrinterConfiguration) -> Bool {
        if let printerUUID, let otherUUID = other.printerUUID {
            return printerUUID == otherUUID
        }
        return PrinterDeviceURI.matches(deviceURI, other.deviceURI)
    }

    var changeToken: String {
        [
            id.uuidString,
            displayName,
            queueName,
            deviceURI
        ].joined(separator: "|")
    }

    static func normalizedDisplayName(_ rawValue: String) -> String {
        rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func validatedQueueName(_ rawValue: String) throws -> String {
        let queueName = rawValue.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard !queueName.isEmpty,
              queueName.count <= maximumQueueNameLength,
              let firstScalar = queueName.unicodeScalars.first,
              isASCIIAlphaNumeric(firstScalar) else {
            throw PrinterConfigurationError.invalidQueueName
        }

        guard queueName.unicodeScalars.allSatisfy({
            isASCIIAlphaNumeric($0) || $0 == "_" || $0 == "-"
        }) else {
            throw PrinterConfigurationError.invalidQueueName
        }

        return queueName
    }

    static func makeQueueName(
        displayName: String,
        hostName: String,
        existingNames: [String]
    ) -> String {
        let source = normalizedDisplayName(displayName).isEmpty
            ? hostName
            : displayName
        let base = sanitizedQueueName(from: source)
        let existing = Set(existingNames.map { $0.lowercased() })

        guard existing.contains(base.lowercased()) else {
            return base
        }

        var suffixNumber = 2

        while true {
            let suffix = "_\(suffixNumber)"
            let prefixLength = max(
                1,
                maximumQueueNameLength - suffix.count
            )
            let prefix = String(base.prefix(prefixLength))
                .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            let candidate = (prefix.isEmpty ? "HP_Laser_102w" : prefix) + suffix

            if !existing.contains(candidate.lowercased()) {
                return candidate
            }

            suffixNumber += 1
        }
    }

    private static func sanitizedQueueName(from rawValue: String) -> String {
        var result = ""

        for scalar in rawValue.unicodeScalars {
            if isASCIIAlphaNumeric(scalar) {
                result.unicodeScalars.append(scalar)
            } else if !result.hasSuffix("_") {
                result.append("_")
            }
        }

        result = result.trimmingCharacters(
            in: CharacterSet(charactersIn: "_")
        )

        if result.isEmpty {
            result = "HP_Laser_102w"
        }

        if let firstScalar = result.unicodeScalars.first,
           !isASCIIAlphaNumeric(firstScalar) {
            result = "HP_" + result
        }

        return String(result.prefix(maximumQueueNameLength))
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }

    private static func isASCIIAlphaNumeric(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 48...57, 65...90, 97...122:
            return true
        default:
            return false
        }
    }
}
