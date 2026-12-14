import Foundation
import Combine

@MainActor
final class PrinterConfigurationStore: ObservableObject {
    @Published private(set) var configurations: [PrinterConfiguration] = []
    @Published private(set) var persistenceError: String?

    private struct StoredConfigurations: Codable {
        let schemaVersion: Int
        let configurations: [PrinterConfiguration]
    }

    private let defaults: UserDefaults
    private let storageKey: String
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = "PrinterConfigurations.v1"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey

        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()

        load()
    }

    @discardableResult
    func save(
        id: UUID?,
        displayName: String,
        queueName: String,
        endpoint: ManualPrinterEndpoint,
        printerUUID: UUID? = nil
    ) throws -> PrinterConfiguration {
        let normalizedDisplayName =
            PrinterConfiguration.normalizedDisplayName(displayName)

        guard !normalizedDisplayName.isEmpty else {
            throw PrinterConfigurationError.emptyDisplayName
        }

        guard normalizedDisplayName.count
                <= PrinterConfiguration.maximumDisplayNameLength else {
            throw PrinterConfigurationError.displayNameTooLong
        }

        let existing = id.flatMap { configurationID in
            configurations.first { $0.id == configurationID }
        }

        let otherNames = configurations
            .filter { $0.id != existing?.id }
            .map(\.queueName)

        let queueNameInput = queueName.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        let resolvedQueueName: String

        if queueNameInput.isEmpty {
            resolvedQueueName = PrinterConfiguration.makeQueueName(
                displayName: normalizedDisplayName,
                hostName: endpoint.hostName,
                existingNames: otherNames
            )
        } else {
            resolvedQueueName = try PrinterConfiguration.validatedQueueName(
                queueNameInput
            )
        }

        guard !otherNames.contains(where: {
            $0.caseInsensitiveCompare(resolvedQueueName) == .orderedSame
        }) else {
            throw PrinterConfigurationError.queueNameAlreadyUsed
        }

        let now = Date()
        let configuration = PrinterConfiguration(
            id: existing?.id ?? id ?? UUID(),
            displayName: normalizedDisplayName,
            queueName: resolvedQueueName,
            endpoint: endpoint,
            createdAt: existing?.createdAt ?? now,
            updatedAt: now,
            printerUUID: printerUUID ?? existing?.printerUUID
        )

        var next = configurations.filter { $0.id != configuration.id }
        next.append(configuration)
        try persist(next)
        return configuration
    }

    func remove(id: UUID) {
        let next = configurations.filter { $0.id != id }
        guard next.count != configurations.count else { return }

        do {
            try persist(next)
        } catch {
            persistenceError = error.localizedDescription
        }
    }

    func configuration(id: UUID) -> PrinterConfiguration? {
        configurations.first { $0.id == id }
    }

    func rememberPrinterUUID(_ uuid: UUID, for configuration: PrinterConfiguration) {
        var next = configurations
        guard let index = next.firstIndex(where: {
            $0.id == configuration.id && $0.changeToken == configuration.changeToken
        }), next[index].printerUUID == nil else { return }
        next[index].printerUUID = uuid
        do {
            // 设备 UUID 是只读发现结果，不参与写入身份。它不应因为一次正常
            // 的连接探测而让刚刚完成的安装核验和测试打印失效。
            try persistDiscoveryMetadata(next)
        } catch {
            persistenceError = error.localizedDescription
        }
    }

    private func load() {
        guard let data = defaults.data(forKey: storageKey) else {
            return
        }

        do {
            let stored = try decoder.decode(
                StoredConfigurations.self,
                from: data
            )

            guard stored.schemaVersion == 1 else {
                persistenceError = "打印机配置版本不受支持，未加载旧数据。"
                return
            }

            var seenQueueNames: Set<String> = []

            configurations = stored.configurations.filter { configuration in
                guard isValid(configuration) else { return false }
                let normalizedQueueName = configuration.queueName.lowercased()
                return seenQueueNames.insert(normalizedQueueName).inserted
            }
            .sorted {
                $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
                    == .orderedAscending
            }
        } catch {
            persistenceError = "无法读取已保存的打印机配置：\(error.localizedDescription)"
        }
    }

    private func persist(_ next: [PrinterConfiguration]) throws {
        let stored = StoredConfigurations(
            schemaVersion: 1,
            configurations: next.sorted {
                $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
                    == .orderedAscending
            }
        )
        let data = try encoder.encode(stored)

        defaults.set(data, forKey: storageKey)
        configurations = stored.configurations
        persistenceError = nil
    }

    private func persistDiscoveryMetadata(_ next: [PrinterConfiguration]) throws {
        // 连接探测只会补写设备 UUID，不改变用户可见身份，也不更新时间戳。
        let stored = StoredConfigurations(schemaVersion: 1, configurations: next)
        let data = try encoder.encode(stored)
        defaults.set(data, forKey: storageKey)
        configurations = next
        persistenceError = nil
    }

    private func isValid(_ configuration: PrinterConfiguration) -> Bool {
        let displayName = PrinterConfiguration.normalizedDisplayName(
            configuration.displayName
        )

        guard !displayName.isEmpty,
              displayName.count <= PrinterConfiguration.maximumDisplayNameLength,
              displayName == configuration.displayName,
              (try? PrinterConfiguration.validatedQueueName(
                configuration.queueName
              )) != nil,
              (try? ManualPrinterEndpoint.fromAdvancedURI(
                configuration.deviceURI
              )) != nil else {
            return false
        }

        return true
    }
}
