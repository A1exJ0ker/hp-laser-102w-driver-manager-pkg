import Foundation
import Combine

@MainActor
final class CUPSQueueDiscoveryManager: ObservableObject {
    @Published private(set) var report: CUPSQueueDiscoveryReport?
    @Published private(set) var isRefreshing = false
    @Published private(set) var isUsingLocalFallback = false

    func refresh(
        configurations: [PrinterConfiguration],
        snapshotProvider: (@MainActor () async throws -> DetectionSnapshot)? = nil
    ) {
        guard !isRefreshing else { return }

        isRefreshing = true

        Task { [weak self] in
            guard let self else { return }
            defer { self.isRefreshing = false }
            if let snapshotProvider, let snapshot = try? await snapshotProvider() {
                self.isUsingLocalFallback = false
                let sharedReport = DetectionSnapshotPresentation.queueDiscoveryReport(
                    from: snapshot, configuration: nil
                )
                self.report = CUPSQueueDiscoveryReport(
                    generatedAt: sharedReport.generatedAt,
                    canEnumerateQueues: sharedReport.canEnumerateQueues,
                    queues: sharedReport.queues,
                    configuredQueues: sharedReport.canEnumerateQueues
                        ? Self.makeConfigurationStatuses(
                            configurations: configurations, queues: sharedReport.queues
                        )
                        : [],
                    errorMessage: sharedReport.errorMessage
                )
                return
            }
            let localReport = await Task.detached {
                Self.discover(configurations: configurations)
            }.value
            self.isUsingLocalFallback = snapshotProvider != nil
            self.report = localReport
        }
    }

    nonisolated static func discover(
        configurations: [PrinterConfiguration]
    ) -> CUPSQueueDiscoveryReport {
        let queueList = runLPStat(["-e"])

        guard queueList.exitCode == 0 else {
            return CUPSQueueDiscoveryReport(
                generatedAt: Date(),
                canEnumerateQueues: false,
                queues: [],
                configuredQueues: [],
                errorMessage: queueList.error.isEmpty
                    ? "无法查询 CUPS 队列列表。"
                    : queueList.error
            )
        }

        let queueNames = parseQueueNames(queueList.output)
        let configuredByName = Dictionary(
            configurations.map { ($0.queueName.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var queues = queueNames.map { queueName -> CUPSQueueSnapshot in
            let queue = inspectQueue(queueName, ownership: .unmanaged)
            guard let configured = configuredByName[queueName.lowercased()],
                  let deviceURI = queue.deviceURI,
                  PrinterDeviceURI.matches(deviceURI, configured.deviceURI) else {
                return queue
            }
            return CUPSQueueSnapshot(
                queueName: queue.queueName,
                ownership: .appManaged,
                detail: queue.detail,
                deviceURI: queue.deviceURI,
                isEnabled: queue.isEnabled,
                isAcceptingRequests: queue.isAcceptingRequests,
                ppdPath: queue.ppdPath,
                ppdExists: queue.ppdExists,
                ppdReadable: queue.ppdReadable,
                ppdManufacturer: queue.ppdManufacturer,
                ppdModelName: queue.ppdModelName,
                ppdNickName: queue.ppdNickName,
                cupsFilterPaths: queue.cupsFilterPaths,
                missingFilterPaths: queue.missingFilterPaths,
                inspectionFailed: queue.inspectionFailed,
                duplicateQueueNames: queue.duplicateQueueNames
            )
        }

        for index in queues.indices {
            guard let uri = queues[index].deviceURI else { continue }
            let name = queues[index].queueName
            queues[index].duplicateQueueNames = queues.compactMap { peer in
                guard peer.queueName != name, let peerURI = peer.deviceURI,
                      PrinterDeviceURI.matches(uri, peerURI) else { return nil }
                return peer.queueName
            }.sorted()
        }

        let sortedQueues = queues.sorted {
            $0.queueName.localizedCaseInsensitiveCompare($1.queueName)
                == .orderedAscending
        }

        return CUPSQueueDiscoveryReport(
            generatedAt: Date(),
            canEnumerateQueues: true,
            queues: sortedQueues,
            configuredQueues: makeConfigurationStatuses(
                configurations: configurations,
                queues: sortedQueues
            ),
            errorMessage: nil
        )
    }

    nonisolated static func makeConfigurationStatuses(
        configurations: [PrinterConfiguration],
        queues: [CUPSQueueSnapshot]
    ) -> [CUPSQueueConfigurationStatus] {
        let queuesByName = Dictionary(
            queues.map { ($0.queueName.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        return configurations.map { configuration in
            guard let queue = queuesByName[
                configuration.queueName.lowercased()
            ] else {
                return CUPSQueueConfigurationStatus(
                    queueName: configuration.queueName,
                    displayName: configuration.displayName,
                    expectedDeviceURI: configuration.deviceURI,
                    queueExists: false,
                    deviceURIMatches: nil,
                    issueDescription: "App 中已配置该队列，但系统中尚未找到。"
                )
            }

            let matches: Bool?
            let issue: String?

            if queue.inspectionFailed {
                matches = nil
                issue = "无法完成该队列的只读查询，未确认系统配置是否一致。"
            } else if let deviceURI = queue.deviceURI {
                let isMatch = deviceURIsMatch(
                    deviceURI,
                    configuration.deviceURI
                )
                matches = isMatch
                issue = isMatch
                    ? nil
                    : "系统队列的设备 URI 与 App 配置不一致。"
            } else {
                matches = nil
                issue = "系统队列没有可读取的设备 URI，未确认配置是否一致。"
            }

            return CUPSQueueConfigurationStatus(
                queueName: configuration.queueName,
                displayName: configuration.displayName,
                expectedDeviceURI: configuration.deviceURI,
                queueExists: true,
                deviceURIMatches: matches,
                issueDescription: issue
            )
        }
        .sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
                == .orderedAscending
        }
    }

    nonisolated static func deviceURIsMatch(
        _ lhs: String,
        _ rhs: String
    ) -> Bool {
        PrinterDeviceURI.matches(lhs, rhs)
    }

    nonisolated static func parseQueueNames(_ output: String) -> [String] {
        Array(
            Set(
                output
                    .split(whereSeparator: \.isNewline)
                    .map {
                        $0.trimmingCharacters(
                            in: .whitespacesAndNewlines
                        )
                    }
                    .filter { DetectionCommandPolicy.isReadOnlyLPStatArguments(["-p", $0]) }
            )
        )
        .sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    nonisolated static func parsePPD(_ content: String) -> PPDDetails {
        var manufacturer: String?
        var modelName: String?
        var nickName: String?
        var filterPaths: [String] = []

        for line in content.split(whereSeparator: \.isNewline) {
            let value = String(line)

            if value.hasPrefix("*Manufacturer:") {
                manufacturer = ppdValue(value)
            } else if value.hasPrefix("*ModelName:") {
                modelName = ppdValue(value)
            } else if value.hasPrefix("*NickName:") {
                nickName = ppdValue(value)
            } else if value.hasPrefix("*cupsFilter:") {
                if let filterLine = ppdValue(value) {
                    let tokens = filterLine.split(
                        whereSeparator: \.isWhitespace
                    )
                    if let path = tokens.last,
                       path.hasPrefix("/") {
                        filterPaths.append(String(path))
                    }
                }
            }
        }

        return PPDDetails(
            manufacturer: manufacturer,
            modelName: modelName,
            nickName: nickName,
            filterPaths: Array(Set(filterPaths)).sorted()
        )
    }

    nonisolated private static func inspectQueue(
        _ queueName: String,
        ownership: CUPSQueueOwnership
    ) -> CUPSQueueSnapshot {
        let statusResult = runLPStat(["-p", queueName, "-l"])
        let deviceResult = runLPStat(["-v", queueName])
        let acceptingResult = runLPStat(["-a", queueName])
        let ppdPath = "/etc/cups/ppd/\(queueName).ppd"
        let ppdURL = URL(fileURLWithPath: ppdPath)
        let ppdExists = FileManager.default.fileExists(atPath: ppdPath)
        let ppdContent = ppdExists ? readTextFile(ppdURL) : nil
        let ppdDetails = ppdContent.map(parsePPD)
            ?? PPDDetails(
                manufacturer: nil,
                modelName: nil,
                nickName: nil,
                filterPaths: []
            )
        let deviceURI = deviceResult.exitCode == 0 ? parseDeviceURI(
            deviceResult.output,
            queueName: queueName
        ) : nil
        let missingFilters = ppdDetails.filterPaths.filter {
            !FileManager.default.fileExists(atPath: $0)
        }
        let inspectionFailed = statusResult.exitCode != 0
            || deviceResult.exitCode != 0
            || acceptingResult.exitCode != 0

        return CUPSQueueSnapshot(
            queueName: queueName,
            ownership: ownership,
            detail: statusResult.output.trimmingCharacters(
                in: .whitespacesAndNewlines
            ),
            deviceURI: deviceURI,
            isEnabled: statusResult.exitCode == 0 ? parseEnabledState(statusResult.output) : nil,
            isAcceptingRequests: acceptingResult.exitCode == 0 ? parseAcceptingState(acceptingResult.output) : nil,
            ppdPath: ppdPath,
            ppdExists: ppdExists,
            ppdReadable: ppdContent != nil,
            ppdManufacturer: ppdDetails.manufacturer,
            ppdModelName: ppdDetails.modelName,
            ppdNickName: ppdDetails.nickName,
            cupsFilterPaths: ppdDetails.filterPaths,
            missingFilterPaths: missingFilters,
            inspectionFailed: inspectionFailed,
            duplicateQueueNames: []
        )
    }

    nonisolated static func parseDeviceURI(
        _ output: String,
        queueName: String
    ) -> String? {
        PrinterDeviceURI.parse(fromLPStat: output)
    }

    nonisolated private static func parseEnabledState(
        _ output: String
    ) -> Bool? {
        let lower = output.lowercased()

        if lower.contains("disabled") || output.contains("已停用") {
            return false
        }
        if lower.contains("enabled since") || output.contains("启用时间") {
            return true
        }
        return nil
    }

    nonisolated private static func parseAcceptingState(
        _ output: String
    ) -> Bool? {
        let lower = output.lowercased()

        if lower.contains("not accepting requests") || output.contains("不接受请求")
            || output.contains("未接受请求") {
            return false
        }
        if lower.contains("accepting requests since")
            || output.contains("正在接受请求") {
            return true
        }
        return nil
    }

    nonisolated private static func ppdValue(_ line: String) -> String? {
        guard let colonIndex = line.firstIndex(of: ":") else {
            return nil
        }

        var value = line[line.index(after: colonIndex)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
            value.removeFirst()
            value.removeLast()
        }

        return value.isEmpty ? nil : value
    }

    nonisolated private static func readTextFile(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }

        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }

        return String(data: data, encoding: .isoLatin1)
    }

    nonisolated private static func runLPStat(
        _ arguments: [String]
    ) -> CommandResult {
        let process = Process()
        let standardOutput = Pipe()
        let standardError = Pipe()

        process.executableURL = URL(fileURLWithPath: "/usr/bin/lpstat")
        process.arguments = arguments
        process.standardOutput = standardOutput
        process.standardError = standardError
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["LC_ALL": "C", "LANG": "C"],
            uniquingKeysWith: { _, newValue in newValue }
        )

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return CommandResult(
                exitCode: -1,
                output: "",
                error: error.localizedDescription
            )
        }

        let output = String(
            data: standardOutput.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
        let error = String(
            data: standardError.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""

        return CommandResult(
            exitCode: process.terminationStatus,
            output: output,
            error: error.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}

struct PPDDetails: Equatable, Sendable {
    let manufacturer: String?
    let modelName: String?
    let nickName: String?
    let filterPaths: [String]
}

private struct CommandResult: Sendable {
    let exitCode: Int32
    let output: String
    let error: String
}
