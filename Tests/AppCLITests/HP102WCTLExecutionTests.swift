import XCTest

private struct MockLocator: HP102WCTLLocating, Sendable {
    let status: HP102WCTLCLIStatus
    func locate() -> HP102WCTLCLIStatus { status }
}

private struct MockProcessRunner: HP102WCTLProcessRunning, Sendable {
    let result: Result<HP102WCTLCommandResult, Error>
    func run(cliPath: String, arguments: [String]) async throws -> HP102WCTLCommandResult {
        try result.get()
    }
}

private struct MockPrivilegedRunner: HP102WCTLPrivilegedRunning, Sendable {
    let result: Result<HP102WCTLCommandResult, Error>
    func run(cliPath: String, arguments: [String]) async throws -> HP102WCTLCommandResult {
        try result.get()
    }
}

private final class RecordingProcessRunner: HP102WCTLProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedCalls: [(cliPath: String, arguments: [String])] = []
    let result: Result<HP102WCTLCommandResult, Error>
    init(result: Result<HP102WCTLCommandResult, Error>) { self.result = result }
    func run(cliPath: String, arguments: [String]) async throws -> HP102WCTLCommandResult {
        record(cliPath: cliPath, arguments: arguments)
        return try result.get()
    }

    private func record(cliPath: String, arguments: [String]) {
        lock.lock()
        recordedCalls.append((cliPath, arguments))
        lock.unlock()
    }

    var calls: [(cliPath: String, arguments: [String])] {
        lock.lock()
        defer { lock.unlock() }
        return recordedCalls
    }
}

private final class RecordingPrivilegedRunner: HP102WCTLPrivilegedRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedCalls: [(cliPath: String, arguments: [String])] = []
    let result: Result<HP102WCTLCommandResult, Error>
    init(result: Result<HP102WCTLCommandResult, Error>) { self.result = result }
    func run(cliPath: String, arguments: [String]) async throws -> HP102WCTLCommandResult {
        record(cliPath: cliPath, arguments: arguments)
        return try result.get()
    }

    private func record(cliPath: String, arguments: [String]) {
        lock.lock()
        recordedCalls.append((cliPath, arguments))
        lock.unlock()
    }

    var calls: [(cliPath: String, arguments: [String])] {
        lock.lock()
        defer { lock.unlock() }
        return recordedCalls
    }
}

final class HP102WCTLExecutionTests: XCTestCase {

    private func readyStatus(path: String = "/Library/Printers/HP-Laser-102w/bin/hp102wctl") -> HP102WCTLCLIStatus {
        HP102WCTLCLIStatus(path: path, exists: true, isRegularFile: true, isExecutable: true, ownerUID: 0, ownerGID: 0, isRootOwned: true)
    }

    private func missingStatus(path: String = "/Library/Printers/HP-Laser-102w/bin/hp102wctl") -> HP102WCTLCLIStatus {
        HP102WCTLCLIStatus(path: path, exists: false, isRegularFile: false, isExecutable: false, ownerUID: nil, ownerGID: nil, isRootOwned: false)
    }

    private func sampleConfiguration() -> InstallConfigurationSnapshot {
        InstallConfigurationSnapshot(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            displayName: "办公室打印机",
            queueName: "HP_Laser_102w",
            deviceURI: "ipp://192.168.1.10/ipp/print",
            changeToken: "token-1",
            connectionState: .confirmed("ok"),
            printerUUID: nil
        )
    }

    private func versionEnvelopeJSON() -> String {
        #"{"command":"version","ok":true,"effectiveUID":501,"realUID":501,"status":"ok","message":"hp102wctl is available","data":{"cliVersion":"1.0.0"},"error":null}"#
    }

    private func reportEnvelopeJSON(command: String, report: Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let reportData = try encoder.encode(AnyEncodableReport(report))
        let base64 = reportData.base64EncodedString()
        let envelope: [String: Any] = [
            "command": command,
            "ok": true,
            "effectiveUID": 501,
            "realUID": 501,
            "status": command == "diagnose" ? "diagnostic_report" : "preflight_report",
            "message": "ok",
            "data": ["reportJSONBase64": base64, "readOnly": true],
            "error": NSNull()
        ]
        let data = try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    func testLocatorReportsMissingCLI() async {
        let service = HP102WCTLClientService(locator: MockLocator(status: missingStatus()))
        let readiness = await service.readiness()
        XCTAssertFalse(readiness.isReady)
        XCTAssertFalse(readiness.status.exists)
        XCTAssertTrue(readiness.message.contains("未找到固定 CLI"))
    }

    func testVersionRunsDirectlyWithoutPrivilege() async throws {
        let runner = RecordingProcessRunner(result: .success(HP102WCTLCommandResult(exitCode: 0, stdout: versionEnvelopeJSON(), stderr: "")))
        let privileged = RecordingPrivilegedRunner(result: .failure(HP102WCTLExecutionError.authorizationFailed("should not run")))
        let service = HP102WCTLClientService(
            locator: MockLocator(status: readyStatus()),
            processRunner: runner,
            privilegedRunner: privileged,
            policy: HP102WCTLExecutionPolicy(),
            requireRootOwnershipForReadOnly: false
        )
        let envelope = try await service.runVersion()
        XCTAssertEqual(envelope.command, "version")
        XCTAssertTrue(envelope.ok)
        XCTAssertEqual(runner.calls.count, 1)
        XCTAssertEqual(runner.calls.first?.arguments, ["version"])
        XCTAssertTrue(privileged.calls.isEmpty)
    }

    func testReadOnlyCommandRejectsPrivilegedInvocationBeforeExecution() async {
        let service = HP102WCTLClientService(
            locator: MockLocator(status: readyStatus()),
            processRunner: MockProcessRunner(result: .success(HP102WCTLCommandResult(exitCode: 0, stdout: versionEnvelopeJSON(), stderr: ""))),
            privilegedRunner: MockPrivilegedRunner(result: .success(HP102WCTLCommandResult(exitCode: 0, stdout: versionEnvelopeJSON(), stderr: ""))),
            policy: HP102WCTLExecutionPolicy(),
            requireRootOwnershipForReadOnly: false
        )
        let invocation = HP102WCTLInvocation(command: .diagnose, arguments: [], requiresAuthorization: true)
        do {
            _ = try await service.executeReadOnly(invocation)
            XCTFail("expected rejection")
        } catch let error as HP102WCTLExecutionError {
            XCTAssertEqual(error, .commandRejectedByPolicy(.diagnose))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testPrivilegedWriteRequiresExplicitAuthorization() async {
        let privileged = RecordingPrivilegedRunner(result: .success(HP102WCTLCommandResult(exitCode: 0, stdout: versionEnvelopeJSON(), stderr: "")))
        let service = HP102WCTLClientService(
            locator: MockLocator(status: readyStatus()),
            processRunner: MockProcessRunner(result: .success(HP102WCTLCommandResult(exitCode: 0, stdout: versionEnvelopeJSON(), stderr: ""))),
            privilegedRunner: privileged,
            policy: HP102WCTLExecutionPolicy(allowedPrivilegedCommands: [.uninstall]),
            requireRootOwnershipForReadOnly: false,
            requireRootOwnershipForPrivileged: false
        )
        let invocation = HP102WCTLCommandBuilder.uninstall()
        do {
            _ = try await service.runPrivilegedWrite(invocation, explicitUserAuthorization: false)
            XCTFail("expected authorizationRequired")
        } catch let error as HP102WCTLExecutionError {
            XCTAssertEqual(error, .authorizationRequired(.uninstall))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertTrue(privileged.calls.isEmpty)
    }

    func testPrivilegedWriteRejectedByRestrictivePolicy() async {
        let privileged = RecordingPrivilegedRunner(result: .success(HP102WCTLCommandResult(exitCode: 0, stdout: versionEnvelopeJSON(), stderr: "")))
        let service = HP102WCTLClientService(
            locator: MockLocator(status: readyStatus()),
            processRunner: MockProcessRunner(result: .success(HP102WCTLCommandResult(exitCode: 0, stdout: versionEnvelopeJSON(), stderr: ""))),
            privilegedRunner: privileged,
            policy: HP102WCTLExecutionPolicy(allowedPrivilegedCommands: []),
            requireRootOwnershipForReadOnly: false,
            requireRootOwnershipForPrivileged: false
        )
        do {
            _ = try await service.runPrivilegedWrite(HP102WCTLCommandBuilder.uninstall(), explicitUserAuthorization: true)
            XCTFail("expected policy rejection")
        } catch let error as HP102WCTLExecutionError {
            XCTAssertEqual(error, .commandRejectedByPolicy(.uninstall))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertTrue(privileged.calls.isEmpty)
    }

    func testPreflightReportDecodesAndPreservesCanProceedFalse() async throws {
        let report = InstallPreflightReport(
            generatedAt: Date(timeIntervalSince1970: 0),
            overallStatus: .warning,
            canProceed: false,
            items: [
                InstallPreflightItem(id: "helper.root", title: "执行身份", status: .warning, summary: "只读", details: "d", expected: nil, actual: nil)
            ],
            plan: nil
        )
        let json = try reportEnvelopeJSON(command: "preflight", report: report)
        let runner = MockProcessRunner(result: .success(HP102WCTLCommandResult(exitCode: 0, stdout: json, stderr: "")))
        let service = HP102WCTLClientService(
            locator: MockLocator(status: readyStatus()),
            processRunner: runner,
            privilegedRunner: MockPrivilegedRunner(result: .failure(HP102WCTLExecutionError.authorizationFailed("no"))),
            policy: HP102WCTLExecutionPolicy(),
            requireRootOwnershipForReadOnly: false
        )
        let decoded = try await service.runPreflight(configuration: sampleConfiguration(), resourceRoot: nil)
        XCTAssertFalse(decoded.canProceed)
        XCTAssertNil(decoded.plan)
        XCTAssertEqual(decoded.items.first?.id, "helper.root")
    }

    func testLocatorRejectsInvalidCLIStates() async {
        let cases: [(HP102WCTLCLIStatus, HP102WCTLExecutionError)] = [
            (
                HP102WCTLCLIStatus(
                    path: "/missing/hp102wctl",
                    exists: false,
                    isRegularFile: false,
                    isExecutable: false,
                    ownerUID: nil,
                    ownerGID: nil,
                    isRootOwned: false
                ),
                .cliNotFound(expectedPath: "/missing/hp102wctl")
            ),
            (
                HP102WCTLCLIStatus(
                    path: "/tmp/hp102wctl",
                    exists: true,
                    isRegularFile: false,
                    isExecutable: false,
                    ownerUID: 0,
                    ownerGID: 0,
                    isRootOwned: true
                ),
                .cliNotRegularFile(path: "/tmp/hp102wctl")
            ),
            (
                HP102WCTLCLIStatus(
                    path: "/tmp/hp102wctl",
                    exists: true,
                    isRegularFile: true,
                    isExecutable: false,
                    ownerUID: 0,
                    ownerGID: 0,
                    isRootOwned: true
                ),
                .cliNotExecutable(path: "/tmp/hp102wctl")
            ),
            (
                HP102WCTLCLIStatus(
                    path: "/tmp/hp102wctl",
                    exists: true,
                    isRegularFile: true,
                    isExecutable: true,
                    ownerUID: 501,
                    ownerGID: 20,
                    isRootOwned: false
                ),
                .cliOwnershipInvalid(path: "/tmp/hp102wctl", owner: 501, group: 20)
            )
        ]

        for (status, expected) in cases {
            let service = HP102WCTLClientService(
                locator: MockLocator(status: status),
                processRunner: MockProcessRunner(result: .success(HP102WCTLCommandResult(exitCode: 0, stdout: versionEnvelopeJSON(), stderr: ""))),
                privilegedRunner: MockPrivilegedRunner(result: .failure(HP102WCTLExecutionError.authorizationFailed("should not run"))),
                requireRootOwnershipForReadOnly: true
            )

            do {
                _ = try await service.runVersion()
                XCTFail("预期拒绝：\(status.path)")
            } catch let error as HP102WCTLExecutionError {
                XCTAssertEqual(error, expected)
            } catch {
                XCTFail("意外错误：\(error)")
            }
        }
    }

    func testDecodeEnvelopeRejectsEmptyOutput() {
        XCTAssertThrowsError(
            try HP102WCTLClientService.decodeEnvelope(
                HP102WCTLCommandResult(exitCode: 0, stdout: "", stderr: "boom"),
                expectedCommand: .version
            )
        ) { error in
            guard case HP102WCTLExecutionError.commandFailed(let command, let exitCode, let message) = error else {
                return XCTFail("意外错误：\(error)")
            }
            XCTAssertEqual(command, "version")
            XCTAssertEqual(exitCode, 0)
            XCTAssertEqual(message, "boom")
        }
    }

    func testDecodeEnvelopeRejectsMalformedJSON() {
        XCTAssertThrowsError(
            try HP102WCTLClientService.decodeEnvelope(
                HP102WCTLCommandResult(exitCode: 0, stdout: "not-json", stderr: ""),
                expectedCommand: .version
            )
        ) { error in
            guard case HP102WCTLExecutionError.invalidJSONResponse = error else {
                return XCTFail("意外错误：\(error)")
            }
        }
    }

    func testDecodeEnvelopePreservesNonZeroExitAndMessage() {
        let stdout = #"{"command":"remove-filter","ok":false,"effectiveUID":501,"realUID":501,"status":"requires_root","message":"需要管理员授权","data":{},"error":null}"#
        XCTAssertThrowsError(
            try HP102WCTLClientService.decodeEnvelope(
                HP102WCTLCommandResult(exitCode: 1, stdout: stdout, stderr: ""),
                expectedCommand: .removeFilter
            )
        ) { error in
            XCTAssertEqual(
                error as? HP102WCTLExecutionError,
                .commandFailed(command: "remove-filter", exitCode: 1, message: "需要管理员授权")
            )
        }
    }

    func testDecodeEnvelopeRejectsOKFalseEvenWhenExitCodeIsZero() {
        let stdout = #"{"command":"version","ok":false,"effectiveUID":501,"realUID":501,"status":"error","message":"失败","data":{},"error":"detail"}"#
        XCTAssertThrowsError(
            try HP102WCTLClientService.decodeEnvelope(
                HP102WCTLCommandResult(exitCode: 0, stdout: stdout, stderr: ""),
                expectedCommand: .version
            )
        ) { error in
            XCTAssertEqual(
                error as? HP102WCTLExecutionError,
                .commandFailed(command: "version", exitCode: 0, message: "失败")
            )
        }
    }

    func testDecodeReportRejectsMissingPayload() {
        let envelope = HP102WCTLResponseEnvelope(
            command: "preflight",
            ok: true,
            effectiveUID: nil,
            realUID: nil,
            status: "preflight_report",
            message: "ok",
            data: nil,
            error: nil
        )
        XCTAssertThrowsError(
            try HP102WCTLClientService.decodeReport(InstallPreflightReport.self, from: envelope)
        ) { error in
            XCTAssertEqual(error as? HP102WCTLExecutionError, .missingReportPayload(command: "preflight"))
        }
    }

    func testDecodeReportRejectsInvalidBase64() {
        let envelope = HP102WCTLResponseEnvelope(
            command: "preflight",
            ok: true,
            effectiveUID: nil,
            realUID: nil,
            status: "preflight_report",
            message: "ok",
            data: ["reportJSONBase64": .string("%%%")],
            error: nil
        )
        XCTAssertThrowsError(
            try HP102WCTLClientService.decodeReport(InstallPreflightReport.self, from: envelope)
        ) { error in
            guard case HP102WCTLExecutionError.invalidJSONResponse(let message) = error else {
                return XCTFail("意外错误：\(error)")
            }
            XCTAssertTrue(message.contains("Base64"))
        }
    }

    func testDecodeReportAcceptsISO8601DatesInPostInstallVerification() throws {
        let report = PostInstallVerificationReport(
            generatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            items: [
                PostInstallCheckItem(
                    id: "postInstall.queue.exists",
                    title: "目标打印队列",
                    status: .passed,
                    summary: "目标队列存在且报告为启用状态",
                    details: "只读读回",
                    expected: "存在",
                    actual: "存在"
                )
            ],
            overallStatus: .passed,
            succeeded: true,
            canConclude: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let base64 = try encoder.encode(report).base64EncodedString()
        let envelope = HP102WCTLResponseEnvelope(
            command: "apply-install",
            ok: true,
            effectiveUID: 0,
            realUID: 501,
            status: "succeeded",
            message: "安装计划已执行。",
            data: ["reportJSONBase64": .string(base64)],
            error: nil
        )

        let decoded = try HP102WCTLClientService.decodeReport(
            PostInstallVerificationReport.self,
            from: envelope
        )
        XCTAssertTrue(decoded.succeeded)
        XCTAssertEqual(decoded.overallStatus, .passed)
        XCTAssertEqual(
            decoded.generatedAt.timeIntervalSince1970,
            1_700_000_000,
            accuracy: 1
        )
    }

    func testDecodeReportAcceptsFailedPostInstallVerification() throws {
        let report = PostInstallVerificationReport(
            generatedAt: Date(timeIntervalSince1970: 1_700_000_100),
            items: [
                PostInstallCheckItem(
                    id: "postInstall.queue.exists",
                    title: "目标打印队列",
                    status: .failed,
                    summary: "目标队列未通过核验",
                    details: "只读读回",
                    expected: "存在",
                    actual: "不存在"
                )
            ],
            overallStatus: .failed,
            succeeded: false,
            canConclude: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let base64 = try encoder.encode(report).base64EncodedString()
        let envelope = HP102WCTLResponseEnvelope(
            command: "apply-install",
            ok: true,
            effectiveUID: 0,
            realUID: 501,
            status: "succeeded",
            message: "安装计划已执行。",
            data: ["reportJSONBase64": .string(base64)],
            error: nil
        )

        let decoded = try HP102WCTLClientService.decodeReport(
            PostInstallVerificationReport.self,
            from: envelope
        )
        XCTAssertFalse(decoded.succeeded)
        XCTAssertTrue(decoded.canConclude)
        XCTAssertEqual(decoded.overallStatus, .failed)
        XCTAssertEqual(decoded.items.first?.status, .failed)
    }

    func testCommandBuilderEncodesFixedArgv() throws {
        let config = sampleConfiguration()
        let invocation = try HP102WCTLCommandBuilder.preflight(configuration: config, resourceRoot: URL(fileURLWithPath: "/tmp/drivers"))
        XCTAssertEqual(invocation.command, .preflight)
        XCTAssertFalse(invocation.requiresAuthorization)
        XCTAssertEqual(invocation.argv.first, "preflight")
        XCTAssertTrue(invocation.argv.contains("--configuration-json-base64"))
        XCTAssertTrue(invocation.argv.contains("--resource-root"))
        XCTAssertTrue(invocation.argv.contains("/tmp/drivers"))
    }

    func testCommandBuilderConfigurationPayloadMatchesStrictCLIContract() throws {
        let config = sampleConfiguration()
        let invocation = try HP102WCTLCommandBuilder.preflight(configuration: config)
        let optionIndex = try XCTUnwrap(
            invocation.argv.firstIndex(of: "--configuration-json-base64")
        )
        let base64Index = invocation.argv.index(after: optionIndex)
        let data = try XCTUnwrap(
            Data(base64Encoded: invocation.argv[base64Index])
        )
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )

        XCTAssertEqual(
            Set(payload.keys),
            [
                "displayName",
                "queueName",
                "deviceURI",
                "changeToken",
                "connectionState"
            ]
        )
        XCTAssertNil(payload["id"])
        XCTAssertEqual(payload["displayName"] as? String, config.displayName)
        XCTAssertEqual(payload["queueName"] as? String, config.queueName)
        XCTAssertEqual(payload["deviceURI"] as? String, config.deviceURI)
        XCTAssertEqual(payload["changeToken"] as? String, config.changeToken)
        XCTAssertNil(payload["printerUUID"])
    }

    func testCommandBuilderPreservesPrinterUUIDInConfigurationPayload() throws {
        let printerUUID = try XCTUnwrap(
            UUID(uuidString: "16A65700-007C-1000-BB49-F8EDFC198BAE")
        )
        let config = InstallConfigurationSnapshot(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            displayName: "HP Laser 102w",
            queueName: "HP_Laser_102w_19_8B_AE",
            deviceURI: "ipp://HPF8EDFC198BAE.local.:631/ipp/print",
            changeToken: "token-1",
            connectionState: .confirmed("HP Laser 102w"),
            printerUUID: printerUUID
        )
        let invocation = try HP102WCTLCommandBuilder.preflight(configuration: config)
        let optionIndex = try XCTUnwrap(
            invocation.argv.firstIndex(of: "--configuration-json-base64")
        )
        let base64Index = invocation.argv.index(after: optionIndex)
        let data = try XCTUnwrap(
            Data(base64Encoded: invocation.argv[base64Index])
        )
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )

        XCTAssertEqual(payload["printerUUID"] as? String, printerUUID.uuidString)
    }

    func testPrivilegedRunnerEnvelopeParser() throws {
        let stdout = Data(#"{"ok":true}"#.utf8).base64EncodedString()
        let stderr = Data("".utf8).base64EncodedString()
        let envelope = "__HP102WCTL_RC__=0\n__HP102WCTL_STDOUT_B64__=\(stdout)\n__HP102WCTL_STDERR_B64__=\(stderr)\n"
        let result = try HP102WCTLAppleScriptPrivilegedRunner.parseEnvelope(envelope)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout, #"{"ok":true}"#)
        XCTAssertEqual(result.stderr, "")
    }

    func testPrivilegedRunnerEnvelopeParserPreservesNonZeroExit() throws {
        let stdout = Data(#"{"ok":false}"#.utf8).base64EncodedString()
        let stderr = Data("err".utf8).base64EncodedString()
        let envelope = "__HP102WCTL_RC__=2\n__HP102WCTL_STDOUT_B64__=\(stdout)\n__HP102WCTL_STDERR_B64__=\(stderr)\n"
        let result = try HP102WCTLAppleScriptPrivilegedRunner.parseEnvelope(envelope)
        XCTAssertEqual(result.exitCode, 2)
        XCTAssertEqual(result.stdout, #"{"ok":false}"#)
        XCTAssertEqual(result.stderr, "err")
    }

    func testSystemProcessRunnerDrainsLargeOutputWithoutDeadlock() async throws {
        // Reproduces the waitUntilExit()-before-read deadlock: 256 KiB is well
        // past the ~64 KiB macOS pipe buffer, so this hangs unless both streams
        // are drained while the child is still running.
        let runner = HP102WCTLSystemProcessRunner()
        let result = try await runner.run(
            cliPath: "/bin/sh",
            arguments: ["-c", "head -c 262144 /dev/zero | tr '\\0' x"]
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout.utf8.count, 262144)
        XCTAssertEqual(result.stderr, "")
    }

    func testSystemProcessRunnerDrainsLargeStdoutAndStderrConcurrently() async throws {
        // Both streams exceed the pipe buffer. Draining them serially would
        // still deadlock when the child blocks on the second stream.
        let runner = HP102WCTLSystemProcessRunner()
        let result = try await runner.run(
            cliPath: "/bin/sh",
            arguments: [
                "-c",
                "head -c 262144 /dev/zero | tr '\\0' o & "
                    + "head -c 262144 /dev/zero | tr '\\0' e 1>&2; wait"
            ]
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout, String(repeating: "o", count: 262144))
        XCTAssertEqual(result.stderr, String(repeating: "e", count: 262144))
    }

    func testPrivilegedRunnerEnvelopeParserRejectsTruncatedBase64() throws {
        // `.ignoreUnknownCharacters` would silently accept this; strict decoding
        // must fail so a corrupted envelope is not mistaken for valid output.
        let envelope = "__HP102WCTL_RC__=0\n__HP102WCTL_STDOUT_B64__=@@not-base64@@\n__HP102WCTL_STDERR_B64__=\n"
        XCTAssertThrowsError(try HP102WCTLAppleScriptPrivilegedRunner.parseEnvelope(envelope))
    }

    func testPrivilegedRunnerShellCommandSetsUmaskAndCleanupTrap() {
        let script = HP102WCTLAppleScriptPrivilegedRunner.testableShellCommand(
            cliPath: "/Library/Printers/HP-Laser-102w/bin/hp102wctl",
            arguments: ["version"]
        )
        XCTAssertTrue(script.contains("umask 077"), "提权临时文件必须对同机其他用户不可读")
        XCTAssertTrue(script.contains("trap 'rm -f \"$OUT\" \"$ERR\"' EXIT"),
                      "脚本异常退出时也必须清理临时文件")
        XCTAssertFalse(script.contains("rm -f \"$OUT\" \"$ERR\"\n"),
                       "结尾不应再保留一次性 rm，清理应交给 trap")
    }


    func testPrivilegedWriteAllowedByCurrentPolicyWhenExplicitlyAuthorized() async throws {
        let envelope = #"{"command":"remove-filter","ok":true,"effectiveUID":0,"realUID":0,"status":"removed","message":"ok","data":{"readOnly":false},"error":null}"#
        let privileged = RecordingPrivilegedRunner(result: .success(HP102WCTLCommandResult(exitCode: 0, stdout: envelope, stderr: "")))
        let service = HP102WCTLClientService(
            locator: MockLocator(status: readyStatus()),
            processRunner: MockProcessRunner(result: .success(HP102WCTLCommandResult(exitCode: 0, stdout: versionEnvelopeJSON(), stderr: ""))),
            privilegedRunner: privileged,
            policy: HP102WCTLExecutionPolicy(),
            requireRootOwnershipForReadOnly: false,
            requireRootOwnershipForPrivileged: false
        )
        let response = try await service.runPrivilegedWrite(HP102WCTLCommandBuilder.removeFilter(), explicitUserAuthorization: true)
        XCTAssertEqual(response.command, "remove-filter")
        XCTAssertTrue(response.ok)
        XCTAssertEqual(privileged.calls.count, 1)
        XCTAssertEqual(privileged.calls.first?.arguments, ["remove-filter"])
    }

    func testPrivilegedWriteRejectsNonWriteCommand() async {
        let privileged = RecordingPrivilegedRunner(result: .success(HP102WCTLCommandResult(exitCode: 0, stdout: versionEnvelopeJSON(), stderr: "")))
        let service = HP102WCTLClientService(
            locator: MockLocator(status: readyStatus()),
            processRunner: MockProcessRunner(result: .success(HP102WCTLCommandResult(exitCode: 0, stdout: versionEnvelopeJSON(), stderr: ""))),
            privilegedRunner: privileged,
            policy: HP102WCTLExecutionPolicy(),
            requireRootOwnershipForReadOnly: false,
            requireRootOwnershipForPrivileged: false
        )
        let invocation = HP102WCTLInvocation(command: .diagnose, arguments: [], requiresAuthorization: true)
        do {
            _ = try await service.runPrivilegedWrite(invocation, explicitUserAuthorization: true)
            XCTFail("expected policy rejection")
        } catch let error as HP102WCTLExecutionError {
            XCTAssertEqual(error, .commandRejectedByPolicy(.diagnose))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertTrue(privileged.calls.isEmpty)
    }

    func testWriteCommandBuilderProducesFixedArgv() throws {
        let config = sampleConfiguration()
        let apply = try HP102WCTLCommandBuilder.applyInstall(configuration: config, resourceRoot: URL(fileURLWithPath: "/tmp/drivers"))
        XCTAssertEqual(apply.command, .applyInstall)
        XCTAssertTrue(apply.requiresAuthorization)
        XCTAssertEqual(apply.argv.first, "apply-install")
        XCTAssertTrue(apply.argv.contains("--configuration-json-base64"))
        XCTAssertTrue(apply.argv.contains("--resource-root"))

        let removeQueue = try HP102WCTLCommandBuilder.removeQueue(queueName: "HP_Laser_102w")
        XCTAssertEqual(removeQueue.argv, ["remove-queue", "--operation-json-base64", removeQueue.argv.last ?? ""])
        XCTAssertTrue(removeQueue.requiresAuthorization)

        let uninstall = HP102WCTLCommandBuilder.uninstall()
        XCTAssertEqual(uninstall.argv, ["uninstall"])
        XCTAssertTrue(uninstall.requiresAuthorization)
    }
}

private struct AnyEncodableReport: Encodable {
    let encodeFunc: (Encoder) throws -> Void
    init<T: Encodable>(_ value: T) {
        encodeFunc = value.encode(to:)
    }
    func encode(to encoder: Encoder) throws { try encodeFunc(encoder) }
}
