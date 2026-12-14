import Foundation
import Darwin

// MARK: - Connection state (moved verbatim from PrinterDiscoveryManager.swift)

enum PrinterConnectionState: Codable, Equatable, Sendable {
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

    var displayMessage: String {
        switch self {
        case .notChecked:
            return "等待 IPP 检测"
        case .checking:
            return "正在查询打印机 IPP 属性……"
        case .networkUnavailable(let reason):
            return "网络连接失败：\(reason)"
        case .portUnavailable(let reason):
            return "打印机端口不可达：\(reason)"
        case .secureConnectionFailed(let reason):
            return "IPPS 安全连接失败：\(reason)"
        case .ippUnavailableOrPathInvalid(let reason):
            return "IPP 服务不可用或资源路径不正确：\(reason)"
        case .responseAbnormal(let reason):
            return "IPP 响应异常：\(reason)"
        case .modelMissing:
            return "IPP 查询成功，但设备未返回型号属性"
        case .modelMismatch(let model):
            return "IPP 查询成功，但返回型号不是 HP Laser 102w：\(model)"
        case .confirmed(let model):
            return "IPP 查询成功，已确认目标型号：\(model)"
        }
    }

    var guidance: String? {
        switch self {
        case .notChecked, .checking, .confirmed:
            return nil
        case .networkUnavailable:
            return "请确认打印机已开机、Mac 与打印机处于同一网络，并允许本 App 访问本地网络。"
        case .portUnavailable:
            return "请确认打印机 IPP 端口正确且未被防火墙拦截，再重新检测。"
        case .secureConnectionFailed:
            return "请检查打印机的 IPPS 证书和设备配置；不要通过关闭 TLS 证书验证绕过问题。"
        case .ippUnavailableOrPathInvalid:
            return "请确认设备支持 IPP，并检查资源路径是否与打印机实际服务一致。"
        case .responseAbnormal:
            return "设备已响应，但返回内容不符合 IPP 预期；请检查设备固件或改用手动地址重新检测。"
        case .modelMissing:
            return "无法确认设备型号，不能将其视为已验证的 HP Laser 102w。"
        case .modelMismatch:
            return "该设备不是已确认的 HP Laser 102w，不应继续进入安装流程。"
        }
    }

    var identityConfirmation: Bool? {
        switch self {
        case .confirmed:
            return true
        case .modelMismatch:
            return false
        default:
            return nil
        }
    }
}

// MARK: - IPP Printer Identity Query types

struct IPPPrinterAttributes: Sendable {
    let printerUUID: UUID?
    let makeAndModel: String?
    let printerName: String?
    let printerState: String?
    let ippVersions: [String]
    let documentFormats: [String]
}

enum IPPPrinterClientError: LocalizedError {
    case invalidEndpoint
    case invalidHTTPResponse
    case httpStatus(Int)
    case invalidIPPResponse
    case ippStatus(Int)
    case missingAttributes

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "打印机地址或 IPP 路径无效"
        case .invalidHTTPResponse:
            return "打印机没有返回有效的 HTTP 响应"
        case .httpStatus(let code):
            return "打印机 HTTP 状态异常：\(code)"
        case .invalidIPPResponse:
            return "打印机返回的 IPP 数据格式无效"
        case .ippStatus(let code):
            return "打印机拒绝 IPP 查询，协议状态码：0x\(String(code, radix: 16))"
        case .missingAttributes:
            return "打印机没有返回可识别的 IPP 属性"
        }
    }
}

// MARK: - Pure IPP codec / classification logic

/// IPP request construction, response parsing and connection-state classification.
///
/// This type deliberately contains **no networking**: it only transforms `Data`
/// and `Error` values so the logic can be unit-tested without `URLSession`.
enum IPPProtocolCodec {

    // MARK: Identity normalization

    static func isTargetModel(_ model: String) -> Bool {
        let normalized = model
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()

        return normalized == "hp laser 102w"
    }

    // MARK: Connection-state classification

    static func connectionState(
        for error: Error,
        port: Int
    ) -> PrinterConnectionState {
        if let ippError = error as? IPPPrinterClientError {
            switch ippError {
            case .invalidEndpoint:
                return .ippUnavailableOrPathInvalid(
                    "打印机地址或 IPP 路径无效"
                )
            case .invalidHTTPResponse:
                return .responseAbnormal("设备没有返回有效的 HTTP 响应")
            case .httpStatus(let code):
                return connectionState(forHTTPStatus: code)
            case .invalidIPPResponse:
                return .responseAbnormal("设备返回的 IPP 数据格式无效")
            case .ippStatus(let code):
                return connectionState(forIPPStatus: code)
            case .missingAttributes:
                return .modelMissing
            }
        }

        if let urlError = error as? URLError {
            return connectionState(
                forURLError: urlError,
                port: port
            )
        }

        return .networkUnavailable(error.localizedDescription)
    }

    static func connectionState(
        forHTTPStatus code: Int
    ) -> PrinterConnectionState {
        switch code {
        case 401, 403:
            return .ippUnavailableOrPathInvalid(
                "HTTP \(code)，设备要求认证或拒绝访问"
            )
        case 404, 405, 410:
            return .ippUnavailableOrPathInvalid(
                "HTTP \(code)，目标路径不存在或未提供该 IPP 操作"
            )
        case 426, 501, 505:
            return .ippUnavailableOrPathInvalid(
                "HTTP \(code)，设备不支持当前协议或请求"
            )
        default:
            return .responseAbnormal("HTTP \(code)")
        }
    }

    static func connectionState(
        forIPPStatus code: Int
    ) -> PrinterConnectionState {
        let formattedCode = "0x\(String(code, radix: 16))"

        switch code {
        case 0x0406, 0x0407, 0x0408:
            return .ippUnavailableOrPathInvalid(
                "IPP 状态 \(formattedCode)，资源不存在或已失效"
            )
        case 0x040a, 0x0501:
            return .ippUnavailableOrPathInvalid(
                "IPP 状态 \(formattedCode)，设备不支持 URI 方案或该操作"
            )
        default:
            return .responseAbnormal("IPP 状态 \(formattedCode)")
        }
    }

    static func connectionState(
        forURLError error: URLError,
        port: Int
    ) -> PrinterConnectionState {
        switch error.code {
        case .cannotFindHost, .dnsLookupFailed:
            return .networkUnavailable("无法解析打印机主机名")
        case .notConnectedToInternet:
            return .networkUnavailable("当前 Mac 未连接可用网络")
        case .networkConnectionLost:
            return .networkUnavailable("网络连接中断")
        case .timedOut:
            return .networkUnavailable("连接超时，打印机未响应")
        case .internationalRoamingOff, .dataNotAllowed:
            return .networkUnavailable("当前网络策略不允许建立连接")
        case .cannotConnectToHost:
            if let posixCode = underlyingPOSIXCode(for: error),
               posixCode == ENETUNREACH || posixCode == EHOSTUNREACH {
                return .networkUnavailable("网络或主机不可达")
            }

            return .portUnavailable("端口 \(port) 拒绝连接或服务未监听")
        case .secureConnectionFailed,
             .serverCertificateHasBadDate,
             .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid,
             .clientCertificateRejected,
             .clientCertificateRequired:
            return .secureConnectionFailed(error.localizedDescription)
        case .badURL, .unsupportedURL:
            return .ippUnavailableOrPathInvalid("URL 或协议不受支持")
        case .badServerResponse, .cannotParseResponse, .httpTooManyRedirects:
            return .responseAbnormal(error.localizedDescription)
        case .cancelled:
            return .networkUnavailable("连接请求已取消")
        case .resourceUnavailable, .cannotLoadFromNetwork:
            return .networkUnavailable(error.localizedDescription)
        default:
            return .networkUnavailable(error.localizedDescription)
        }
    }

    static func underlyingPOSIXCode(for error: URLError) -> Int32? {
        let nsError = error as NSError
        guard let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
              underlying.domain == NSPOSIXErrorDomain else {
            return nil
        }

        return Int32(underlying.code)
    }

    // MARK: Request encoding

    private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    private static func appendAttribute(
        tag: UInt8,
        name: String,
        value: String,
        to data: inout Data
    ) {
        let nameData = Data(name.utf8)
        let valueData = Data(value.utf8)

        data.append(tag)
        appendUInt16(UInt16(nameData.count), to: &data)
        data.append(nameData)
        appendUInt16(UInt16(valueData.count), to: &data)
        data.append(valueData)
    }

    static func makeRequest(printerURI: String) -> Data {
        var data = Data()

        // IPP/1.1, Get-Printer-Attributes, request-id = 1
        data.append(contentsOf: [0x01, 0x01])
        appendUInt16(0x000B, to: &data)
        appendUInt32(1, to: &data)

        // Operation Attributes
        data.append(0x01)

        appendAttribute(
            tag: 0x47,
            name: "attributes-charset",
            value: "utf-8",
            to: &data
        )

        appendAttribute(
            tag: 0x48,
            name: "attributes-natural-language",
            value: "en",
            to: &data
        )

        appendAttribute(
            tag: 0x45,
            name: "printer-uri",
            value: printerURI,
            to: &data
        )

        let requested = [
            "printer-make-and-model",
            "printer-name",
            "printer-state",
            "printer-state-reasons",
            "ipp-versions-supported",
            "document-format-supported",
            "printer-uri-supported",
            "printer-uuid"
        ]

        for (index, attribute) in requested.enumerated() {
            appendAttribute(
                tag: 0x44,
                name: index == 0 ? "requested-attributes" : "",
                value: attribute,
                to: &data
            )
        }

        // End of attributes
        data.append(0x03)
        return data
    }

    // MARK: Response decoding

    static func parseResponse(_ data: Data) throws -> IPPPrinterAttributes {
        let bytes = [UInt8](data)

        guard bytes.count >= 8 else {
            throw IPPPrinterClientError.invalidIPPResponse
        }

        let status = (Int(bytes[2]) << 8) | Int(bytes[3])

        // IPP successful status codes occupy 0x0000...0x00ff.
        guard status < 0x0100 else {
            throw IPPPrinterClientError.ippStatus(status)
        }

        var offset = 8
        var currentName = ""
        var attributes: [String: [String]] = [:]

        while offset < bytes.count {
            let tag = bytes[offset]
            offset += 1

            if tag == 0x03 {
                break
            }

            // Attribute group delimiter.
            if tag <= 0x0f {
                currentName = ""
                continue
            }

            guard offset + 2 <= bytes.count else {
                throw IPPPrinterClientError.invalidIPPResponse
            }

            let nameLength = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
            offset += 2

            guard offset + nameLength + 2 <= bytes.count else {
                throw IPPPrinterClientError.invalidIPPResponse
            }

            let nameBytes = bytes[offset..<(offset + nameLength)]
            offset += nameLength

            let valueLength = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
            offset += 2

            guard offset + valueLength <= bytes.count else {
                throw IPPPrinterClientError.invalidIPPResponse
            }

            let valueBytes = bytes[offset..<(offset + valueLength)]
            offset += valueLength

            if nameLength > 0 {
                currentName = String(decoding: nameBytes, as: UTF8.self)
            }

            guard !currentName.isEmpty else { continue }

            let value: String

            switch tag {
            case 0x21, 0x23:
                if valueLength == 4 {
                    let raw = valueBytes
                    let number = (UInt32(raw[raw.startIndex]) << 24)
                        | (UInt32(raw[raw.startIndex + 1]) << 16)
                        | (UInt32(raw[raw.startIndex + 2]) << 8)
                        | UInt32(raw[raw.startIndex + 3])
                    value = String(number)
                } else {
                    continue
                }

            case 0x22:
                value = valueBytes.first == 0 ? "false" : "true"

            case 0x41, 0x42, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49:
                value = String(decoding: valueBytes, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)

            default:
                continue
            }

            if !value.isEmpty {
                attributes[currentName, default: []].append(value)
            }
        }

        let makeAndModel = attributes["printer-make-and-model"]?.first
        let printerName = attributes["printer-name"]?.first

        let printerState: String?
        switch attributes["printer-state"]?.first {
        case "3": printerState = "空闲"
        case "4": printerState = "正在处理"
        case "5": printerState = "已停止"
        case .some(let value): printerState = "状态代码 \(value)"
        case .none: printerState = nil
        }

        guard makeAndModel != nil
                || printerName != nil
                || printerState != nil
                || attributes["ipp-versions-supported"] != nil else {
            throw IPPPrinterClientError.missingAttributes
        }

        return IPPPrinterAttributes(
            printerUUID: attributes["printer-uuid"]?.first.flatMap { value in
                let prefix = "urn:uuid:"
                guard value.lowercased().hasPrefix(prefix) else { return nil }
                return UUID(uuidString: String(value.dropFirst(prefix.count)))
            },
            makeAndModel: makeAndModel,
            printerName: printerName,
            printerState: printerState,
            ippVersions: attributes["ipp-versions-supported"] ?? [],
            documentFormats: attributes["document-format-supported"] ?? []
        )
    }
}

// MARK: - IPP Printer Identity Query

enum IPPPrinterClient {
    static func query(
        hostName: String,
        port: Int,
        resourcePath: String,
        isSecure: Bool
    ) async throws -> IPPPrinterAttributes {

        let host = hostName.hasSuffix(".")
            ? String(hostName.dropLast())
            : hostName

        var path = resourcePath
        while path.hasPrefix("/") {
            path.removeFirst()
        }

        guard !host.isEmpty, (1...65535).contains(port), !path.isEmpty else {
            throw IPPPrinterClientError.invalidEndpoint
        }

        let ippScheme = isSecure ? "ipps" : "ipp"
        let httpScheme = isSecure ? "https" : "http"

        guard var endpoint = URLComponents() as URLComponents? else {
            throw IPPPrinterClientError.invalidEndpoint
        }

        endpoint.scheme = httpScheme
        endpoint.host = host
        endpoint.port = port
        endpoint.path = "/" + path

        guard let requestURL = endpoint.url else {
            throw IPPPrinterClientError.invalidEndpoint
        }

        var printerURI = URLComponents()
        printerURI.scheme = ippScheme
        printerURI.host = host
        printerURI.port = port
        printerURI.path = "/" + path

        guard let printerURIString = printerURI.string else {
            throw IPPPrinterClientError.invalidEndpoint
        }

        var request = URLRequest(url: requestURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 7
        request.setValue("application/ipp", forHTTPHeaderField: "Content-Type")
        request.setValue("application/ipp", forHTTPHeaderField: "Accept")
        request.httpBody = IPPProtocolCodec.makeRequest(printerURI: printerURIString)

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw IPPPrinterClientError.invalidHTTPResponse
        }

        guard http.statusCode == 200 else {
            throw IPPPrinterClientError.httpStatus(http.statusCode)
        }

        return try IPPProtocolCodec.parseResponse(data)
    }
}
