import Foundation

struct HP102WCTLCLIReadiness: Sendable, Equatable {
    let status: HP102WCTLCLIStatus
    let message: String

    init(status: HP102WCTLCLIStatus) {
        self.status = status
        if status.isReady {
            self.message = "固定 CLI 已就绪：\(status.path)"
        } else if !status.exists {
            self.message = "未找到固定 CLI：\(status.path)。请安装 HP Laser 102w Driver Manager PKG 后再试。"
        } else if !status.isRegularFile {
            self.message = "固定 CLI 路径不是普通文件：\(status.path)"
        } else if !status.isExecutable {
            self.message = "固定 CLI 不可执行：\(status.path)"
        } else if !status.isRootOwned {
            self.message = "固定 CLI 属主不是 root:wheel：\(status.path)。请重新安装 PKG。"
        } else {
            self.message = status.summary
        }
    }

    var isReady: Bool { status.isReady }
}

protocol HP102WCTLClientServicing: Sendable {
    func readiness() async -> HP102WCTLCLIReadiness
    func runVersion() async throws -> HP102WCTLResponseEnvelope
    func runDiagnose(configuration: InstallConfigurationSnapshot, resourceRoot: URL?) async throws -> DiagnosticReport
    func runPreflight(configuration: InstallConfigurationSnapshot, resourceRoot: URL?) async throws -> InstallPreflightReport

    func runApplyInstall(configuration: InstallConfigurationSnapshot, resourceRoot: URL?, explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope
    func runRepairFilter(configuration: InstallConfigurationSnapshot, resourceRoot: URL?, explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope
    func runUpgradeFilter(configuration: InstallConfigurationSnapshot, resourceRoot: URL?, explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope
    func runRestorePPD(configuration: InstallConfigurationSnapshot, resourceRoot: URL?, explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope
    func runRemoveQueue(queueName: String, explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope
    func runRepairQueueState(queueName: String, operation: QueueStateRepair, explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope
    func runRemoveFilter(explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope
    func runUninstall(explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope
}

/// App-side execution service for the fixed privileged CLI.
///
/// - Read-only commands (`version`, `diagnose`, `preflight`) run directly via Process.
///   They do not request administrator authorization.
/// - Privileged/write commands must be executed through `runPrivilegedWrite(...)`,
///   which requires an explicit per-operation authorization intent and uses the
///   macOS administrator authorization dialog. Write commands remain
///   policy-gated and map to implemented CLI subcommands.
///
/// No shell passthrough, no free-form argv, no persistent privileged daemon.
actor HP102WCTLClientService: HP102WCTLClientServicing {
    private let locator: HP102WCTLLocating
    private let processRunner: HP102WCTLProcessRunning
    private let privilegedRunner: HP102WCTLPrivilegedRunning
    private let policy: HP102WCTLExecutionPolicy
    private let requireRootOwnershipForReadOnly: Bool
    private let requireRootOwnershipForPrivileged: Bool

    init(
        locator: HP102WCTLLocating = HP102WCTLDefaultLocator(),
        processRunner: HP102WCTLProcessRunning = HP102WCTLSystemProcessRunner(),
        privilegedRunner: HP102WCTLPrivilegedRunning = HP102WCTLAppleScriptPrivilegedRunner(),
        policy: HP102WCTLExecutionPolicy = HP102WCTLExecutionPolicy(),
        requireRootOwnershipForReadOnly: Bool = false,
        requireRootOwnershipForPrivileged: Bool = true
    ) {
        self.locator = locator
        self.processRunner = processRunner
        self.privilegedRunner = privilegedRunner
        self.policy = policy
        self.requireRootOwnershipForReadOnly = requireRootOwnershipForReadOnly
        self.requireRootOwnershipForPrivileged = requireRootOwnershipForPrivileged
    }

    func readiness() async -> HP102WCTLCLIReadiness {
        HP102WCTLCLIReadiness(status: locator.locate())
    }

    func runVersion() async throws -> HP102WCTLResponseEnvelope {
        let invocation = HP102WCTLCommandBuilder.version()
        return try await executeReadOnly(invocation)
    }

    func runDiagnose(
        configuration: InstallConfigurationSnapshot,
        resourceRoot: URL? = nil
    ) async throws -> DiagnosticReport {
        let invocation = try HP102WCTLCommandBuilder.diagnose(
            configuration: configuration,
            resourceRoot: resourceRoot
        )
        let envelope = try await executeReadOnly(invocation)
        return try Self.decodeReport(DiagnosticReport.self, from: envelope)
    }

    func runPreflight(
        configuration: InstallConfigurationSnapshot,
        resourceRoot: URL? = nil
    ) async throws -> InstallPreflightReport {
        let invocation = try HP102WCTLCommandBuilder.preflight(
            configuration: configuration,
            resourceRoot: resourceRoot
        )
        let envelope = try await executeReadOnly(invocation)
        return try Self.decodeReport(InstallPreflightReport.self, from: envelope)
    }

    // MARK: - Explicit per-operation privileged writes
    // Each method requires explicit user confirmation for that specific action.
    // The CLI receives fixed argv and revalidates state in-process as root.

    func runApplyInstall(configuration: InstallConfigurationSnapshot, resourceRoot: URL? = nil, explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope {
        try await runPrivilegedWrite(try HP102WCTLCommandBuilder.applyInstall(configuration: configuration, resourceRoot: resourceRoot), explicitUserAuthorization: explicitUserAuthorization)
    }

    func runRepairFilter(configuration: InstallConfigurationSnapshot, resourceRoot: URL? = nil, explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope {
        try await runPrivilegedWrite(try HP102WCTLCommandBuilder.repairFilter(configuration: configuration, resourceRoot: resourceRoot), explicitUserAuthorization: explicitUserAuthorization)
    }

    func runUpgradeFilter(configuration: InstallConfigurationSnapshot, resourceRoot: URL? = nil, explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope {
        try await runPrivilegedWrite(try HP102WCTLCommandBuilder.upgradeFilter(configuration: configuration, resourceRoot: resourceRoot), explicitUserAuthorization: explicitUserAuthorization)
    }

    func runRestorePPD(configuration: InstallConfigurationSnapshot, resourceRoot: URL? = nil, explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope {
        try await runPrivilegedWrite(try HP102WCTLCommandBuilder.restorePPD(configuration: configuration, resourceRoot: resourceRoot), explicitUserAuthorization: explicitUserAuthorization)
    }

    func runRemoveQueue(queueName: String, explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope {
        try await runPrivilegedWrite(try HP102WCTLCommandBuilder.removeQueue(queueName: queueName), explicitUserAuthorization: explicitUserAuthorization)
    }

    func runRepairQueueState(queueName: String, operation: QueueStateRepair, explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope {
        try await runPrivilegedWrite(try HP102WCTLCommandBuilder.repairQueueState(queueName: queueName, operation: operation), explicitUserAuthorization: explicitUserAuthorization)
    }

    func runRemoveFilter(explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope {
        try await runPrivilegedWrite(HP102WCTLCommandBuilder.removeFilter(), explicitUserAuthorization: explicitUserAuthorization)
    }

    func runUninstall(explicitUserAuthorization: Bool) async throws -> HP102WCTLResponseEnvelope {
        try await runPrivilegedWrite(HP102WCTLCommandBuilder.uninstall(), explicitUserAuthorization: explicitUserAuthorization)
    }

    /// Executes a privileged write command. This is the only path that may
    /// trigger macOS administrator authorization. Callers must only invoke it
    /// for an explicit, user-confirmed operation.
    func runPrivilegedWrite(
        _ invocation: HP102WCTLInvocation,
        explicitUserAuthorization: Bool
    ) async throws -> HP102WCTLResponseEnvelope {
        try policy.validate(invocation)
        guard invocation.requiresAuthorization else {
            throw HP102WCTLExecutionError.commandRejectedByPolicy(invocation.command)
        }
        guard explicitUserAuthorization else {
            throw HP102WCTLExecutionError.authorizationRequired(invocation.command)
        }
        let cliPath = try validatedCLIPath(requireRootOwnership: requireRootOwnershipForPrivileged)
        let result = try await privilegedRunner.run(cliPath: cliPath, arguments: invocation.argv)
        return try Self.decodeEnvelope(result, expectedCommand: invocation.command)
    }

    func executeReadOnly(_ invocation: HP102WCTLInvocation) async throws -> HP102WCTLResponseEnvelope {
        try policy.validate(invocation)
        guard !invocation.requiresAuthorization else {
            throw HP102WCTLExecutionError.authorizationRequired(invocation.command)
        }
        let cliPath = try validatedCLIPath(requireRootOwnership: requireRootOwnershipForReadOnly)
        let result = try await processRunner.run(cliPath: cliPath, arguments: invocation.argv)
        return try Self.decodeEnvelope(result, expectedCommand: invocation.command)
    }

    private func validatedCLIPath(requireRootOwnership: Bool) throws -> String {
        let status = locator.locate()
        guard status.exists else {
            throw HP102WCTLExecutionError.cliNotFound(expectedPath: status.path)
        }
        guard status.isRegularFile else {
            throw HP102WCTLExecutionError.cliNotRegularFile(path: status.path)
        }
        guard status.isExecutable else {
            throw HP102WCTLExecutionError.cliNotExecutable(path: status.path)
        }
        if requireRootOwnership, !status.isRootOwned {
            throw HP102WCTLExecutionError.cliOwnershipInvalid(
                path: status.path,
                owner: status.ownerUID ?? -1,
                group: status.ownerGID ?? -1
            )
        }
        return status.path
    }

    static func decodeEnvelope(
        _ result: HP102WCTLCommandResult,
        expectedCommand: HP102WCTLCommand
    ) throws -> HP102WCTLResponseEnvelope {
        let trimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw HP102WCTLExecutionError.commandFailed(
                command: expectedCommand.rawValue,
                exitCode: result.exitCode,
                message: message.isEmpty ? "CLI 未输出 JSON" : message
            )
        }
        let data = Data(trimmed.utf8)
        let envelope: HP102WCTLResponseEnvelope
        do {
            envelope = try JSONDecoder().decode(HP102WCTLResponseEnvelope.self, from: data)
        } catch {
            throw HP102WCTLExecutionError.invalidJSONResponse(error.localizedDescription)
        }
        if !envelope.ok || result.exitCode != 0 {
            let message = envelope.message.isEmpty ? (envelope.error ?? "未知错误") : envelope.message
            throw HP102WCTLExecutionError.commandFailed(
                command: expectedCommand.rawValue,
                exitCode: result.exitCode,
                message: message
            )
        }
        return envelope
    }

    static func decodeReport<T: Decodable>(
        _ type: T.Type,
        from envelope: HP102WCTLResponseEnvelope
    ) throws -> T {
        guard let base64 = envelope.data?["reportJSONBase64"]?.stringValue else {
            throw HP102WCTLExecutionError.missingReportPayload(command: envelope.command)
        }
        guard let reportData = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
            throw HP102WCTLExecutionError.invalidJSONResponse("reportJSONBase64 不是有效 Base64")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(T.self, from: reportData)
        } catch {
            throw HP102WCTLExecutionError.invalidJSONResponse(error.localizedDescription)
        }
    }
}
