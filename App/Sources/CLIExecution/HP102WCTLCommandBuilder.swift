import Foundation

enum HP102WCTLCommandBuilder {

    static func version() -> HP102WCTLInvocation {
        HP102WCTLInvocation(command: .version, arguments: [], requiresAuthorization: false)
    }

    static func diagnose(
        configuration: InstallConfigurationSnapshot,
        resourceRoot: URL? = nil
    ) throws -> HP102WCTLInvocation {
        var arguments = [
            "--configuration-json-base64",
            try encodeConfiguration(configuration)
        ]
        appendResourceRoot(resourceRoot, to: &arguments)
        return HP102WCTLInvocation(command: .diagnose, arguments: arguments, requiresAuthorization: false)
    }

    static func preflight(
        configuration: InstallConfigurationSnapshot,
        resourceRoot: URL? = nil
    ) throws -> HP102WCTLInvocation {
        var arguments = [
            "--configuration-json-base64",
            try encodeConfiguration(configuration)
        ]
        appendResourceRoot(resourceRoot, to: &arguments)
        return HP102WCTLInvocation(command: .preflight, arguments: arguments, requiresAuthorization: false)
    }

    // MARK: - Privileged write commands
    // No plan ID/token crosses process boundary. CLI revalidates and derives
    // an ephemeral plan in the same root process after explicit authorization.

    static func applyInstall(
        configuration: InstallConfigurationSnapshot,
        resourceRoot: URL? = nil
    ) throws -> HP102WCTLInvocation {
        try configurationWriteInvocation(.applyInstall, configuration: configuration, resourceRoot: resourceRoot)
    }

    static func repairFilter(
        configuration: InstallConfigurationSnapshot,
        resourceRoot: URL? = nil
    ) throws -> HP102WCTLInvocation {
        try configurationWriteInvocation(.repairFilter, configuration: configuration, resourceRoot: resourceRoot)
    }

    static func upgradeFilter(
        configuration: InstallConfigurationSnapshot,
        resourceRoot: URL? = nil
    ) throws -> HP102WCTLInvocation {
        try configurationWriteInvocation(.upgradeFilter, configuration: configuration, resourceRoot: resourceRoot)
    }

    static func restorePPD(
        configuration: InstallConfigurationSnapshot,
        resourceRoot: URL? = nil
    ) throws -> HP102WCTLInvocation {
        try configurationWriteInvocation(.restorePPD, configuration: configuration, resourceRoot: resourceRoot)
    }

    static func removeQueue(
        queueName: String
    ) throws -> HP102WCTLInvocation {
        try queueOperationInvocation(.removeQueue, queueName: queueName)
    }

    static func repairQueueState(
        queueName: String,
        operation: QueueStateRepair
    ) throws -> HP102WCTLInvocation {
        let payload = QueueStateRepairOperation(queueName: queueName, operation: operation.rawValue)
        return HP102WCTLInvocation(
            command: .repairQueueState,
            arguments: [
                "--operation-json-base64",
                try encodeJSON(payload)
            ],
            requiresAuthorization: true
        )
    }

    static func removeFilter() -> HP102WCTLInvocation {
        HP102WCTLInvocation(command: .removeFilter, arguments: [], requiresAuthorization: true)
    }

    static func uninstall() -> HP102WCTLInvocation {
        HP102WCTLInvocation(command: .uninstall, arguments: [], requiresAuthorization: true)
    }

    private static func configurationWriteInvocation(
        _ command: HP102WCTLCommand,
        configuration: InstallConfigurationSnapshot,
        resourceRoot: URL?
    ) throws -> HP102WCTLInvocation {
        var arguments = [
            "--configuration-json-base64",
            try encodeConfiguration(configuration)
        ]
        appendResourceRoot(resourceRoot, to: &arguments)
        return HP102WCTLInvocation(command: command, arguments: arguments, requiresAuthorization: true)
    }

    private static func queueOperationInvocation(
        _ command: HP102WCTLCommand,
        queueName: String
    ) throws -> HP102WCTLInvocation {
        let payload = QueueNameOperation(queueName: queueName)
        return HP102WCTLInvocation(
            command: command,
            arguments: [
                "--operation-json-base64",
                try encodeJSON(payload)
            ],
            requiresAuthorization: true
        )
    }

    private static func appendResourceRoot(_ resourceRoot: URL?, to arguments: inout [String]) {
        guard let resourceRoot else { return }
        arguments.append("--resource-root")
        arguments.append(resourceRoot.standardizedFileURL.path)
    }

    private static func encodeConfiguration(_ configuration: InstallConfigurationSnapshot) throws -> String {
        try encodeJSON(CLIConfigurationPayload(configuration))
    }

    private static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        return data.base64EncodedString()
    }
}

/// Wire format accepted by the installed `hp102wctl` strict decoder.
///
/// The App's snapshot includes an internal `id` that is not part of the CLI
/// protocol. Keep the boundary explicit so adding another App-only field does
/// not turn every read-only command into "配置 JSON 含未知字段".
private struct CLIConfigurationPayload: Encodable, Sendable {
    let displayName: String
    let queueName: String
    let deviceURI: String
    let changeToken: String
    let connectionState: PrinterConnectionState?
    let printerUUID: UUID?

    init(_ configuration: InstallConfigurationSnapshot) {
        self.displayName = configuration.displayName
        self.queueName = configuration.queueName
        self.deviceURI = configuration.deviceURI
        self.changeToken = configuration.changeToken
        self.connectionState = configuration.connectionState
        self.printerUUID = configuration.printerUUID
    }
}

private struct QueueNameOperation: Encodable, Sendable {
    let queueName: String
}

private struct QueueStateRepairOperation: Encodable, Sendable {
    let queueName: String
    let operation: String
}
