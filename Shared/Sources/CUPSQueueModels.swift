import Foundation

struct QueueAddressChange: Codable, Sendable {
    let queueName: String
    let oldURI: String
    let newURI: String
    let printerUUID: UUID
}

enum QueueStateRepair: String, CaseIterable, Sendable, Identifiable {
    case enable
    case acceptJobs

    var id: Self { self }

    var title: String {
        switch self {
        case .enable: "启用队列"
        case .acceptJobs: "恢复接收任务"
        }
    }

    func applies(to queue: CUPSQueueSnapshot) -> Bool {
        switch self {
        case .enable: queue.isEnabled == false
        case .acceptJobs: queue.isAcceptingRequests == false
        }
    }
}

enum CUPSQueueOwnership: String, Codable, Sendable {
    case appManaged
    case unmanaged

    var displayName: String {
        switch self {
        case .appManaged:
            return "本 App 配置"
        case .unmanaged:
            return "归属未确认"
        }
    }
}

struct CUPSQueueSnapshot: Codable, Identifiable, Sendable {
    var id: String { queueName }

    let queueName: String
    let ownership: CUPSQueueOwnership
    let detail: String
    let deviceURI: String?
    let isEnabled: Bool?
    let isAcceptingRequests: Bool?
    let ppdPath: String
    let ppdExists: Bool
    let ppdReadable: Bool
    let ppdManufacturer: String?
    let ppdModelName: String?
    let ppdNickName: String?
    let cupsFilterPaths: [String]
    let missingFilterPaths: [String]
    let inspectionFailed: Bool
    var duplicateQueueNames: [String]

    var redactedDeviceURI: String? {
        guard let deviceURI,
              var components = URLComponents(string: deviceURI) else {
            return deviceURI
        }

        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string
    }

    var modelDescription: String? {
        ppdNickName ?? ppdModelName
    }

    var needsAttention: Bool {
        !ppdExists
            || !ppdReadable
            || isEnabled == false
            || isAcceptingRequests == false
            || !missingFilterPaths.isEmpty
            || inspectionFailed
            || !duplicateQueueNames.isEmpty
    }
}

struct CUPSQueueConfigurationStatus: Codable, Sendable, Identifiable {
    var id: String { queueName.lowercased() }

    let queueName: String
    let displayName: String
    let expectedDeviceURI: String
    let queueExists: Bool
    let deviceURIMatches: Bool?

    /// 面向用户的配置对照说明；配置一致时为 nil。
    let issueDescription: String?
}

struct CUPSQueueDiscoveryReport: Codable, Sendable {
    let generatedAt: Date
    let canEnumerateQueues: Bool
    let queues: [CUPSQueueSnapshot]
    let configuredQueues: [CUPSQueueConfigurationStatus]
    let errorMessage: String?
}

enum PrinterDeviceURI {
    // lpstat 的输出会随系统语言本地化。不能依赖英文冒号或固定前缀，
    // 直接定位 URI scheme 的起始位置，再取到行尾。
    static func parse(fromLPStat output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            let text = String(line)

            guard let schemeSeparator = text.range(of: "://") else {
                continue
            }

            var schemeStart = schemeSeparator.lowerBound

            while schemeStart > text.startIndex {
                let previousIndex = text.index(before: schemeStart)
                let character = text[previousIndex]

                guard character.isLetter
                        || character.isNumber
                        || character == "+"
                        || character == "-"
                        || character == "." else {
                    break
                }

                schemeStart = previousIndex
            }

            guard schemeStart < schemeSeparator.lowerBound else {
                continue
            }

            let uri = String(text[schemeStart...]).trimmingCharacters(
                in: .whitespacesAndNewlines
            )

            if !uri.isEmpty {
                return uri
            }
        }

        return nil
    }

    static func matches(_ lhs: String, _ rhs: String) -> Bool {
        guard let lhsComponents = URLComponents(string: lhs),
              let rhsComponents = URLComponents(string: rhs),
              let lhsScheme = lhsComponents.scheme?.lowercased(),
              let rhsScheme = rhsComponents.scheme?.lowercased(),
              let lhsHost = lhsComponents.host?.lowercased(),
              let rhsHost = rhsComponents.host?.lowercased() else {
            return lhs.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(
                    rhs.trimmingCharacters(in: .whitespacesAndNewlines)
                ) == .orderedSame
        }

        func normalizedPath(_ components: URLComponents) -> String {
            components.path.isEmpty ? "/" : components.path
        }

        func normalizedHost(_ host: String, scheme: String) -> Substring {
            // Bonjour can return a fully qualified DNS name with its root dot.
            if (scheme == "ipp" || scheme == "ipps"), host.hasSuffix(".") {
                return host.dropLast()
            }
            return host[...]
        }

        return lhsScheme == rhsScheme
            && normalizedHost(lhsHost, scheme: lhsScheme) == normalizedHost(rhsHost, scheme: rhsScheme)
            && (lhsComponents.port ?? 631) == (rhsComponents.port ?? 631)
            && normalizedPath(lhsComponents) == normalizedPath(rhsComponents)
    }
}
