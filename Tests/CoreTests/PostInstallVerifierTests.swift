import XCTest
import Foundation

/// 模块 10 安装后只读验证测试：runner 与 hashProvider 全部注入 mock，
/// 不启动真实进程、不读取真实系统文件、不触碰 CUPS 队列与打印系统。
final class PostInstallVerifierTests: XCTestCase {

    private static let queueName = "HP_Laser_102w"
    private static let deviceURI = "ipp://printer.local:631/ipp/print"

    // MARK: - Test doubles

    private final class MockRunner {
        var calls: [(launchPath: String, arguments: [String])] = []
        private let handler: (String, [String]) throws -> CUPSCommandResult

        init(
            handler: @escaping (String, [String]) throws -> CUPSCommandResult
        ) {
            self.handler = handler
        }

        func run(
            _ launchPath: String,
            _ arguments: [String]
        ) throws -> CUPSCommandResult {
            calls.append((launchPath, arguments))
            return try handler(launchPath, arguments)
        }
    }

    private enum RunnerFailure: Error {
        case unavailable
    }

    private func makeSnapshot() -> InstallConfigurationSnapshot {
        let configuration = PrinterConfiguration(
            id: UUID(),
            displayName: "HP Laser 102w",
            queueName: Self.queueName,
            endpoint: ManualPrinterEndpoint(
                hostName: "printer.local",
                port: 631,
                resourcePath: "/ipp/print",
                isSecure: false
            ),
            createdAt: Date(),
            updatedAt: Date()
        )
        return InstallConfigurationSnapshot(configuration: configuration)
    }

    private func makeQueueConfiguration() -> InstallQueueConfiguration {
        InstallQueueConfiguration(
            queueName: Self.queueName,
            deviceURI: Self.deviceURI,
            displayName: "HP Laser 102w",
            ppdSourcePath: nil,
            ppdSHA256: DriverResourceIntegrity.expectedPPDSHA256,
            cupsFilterPath: DriverResourceIntegrity.expectedCUPSFilterPath
        )
    }

    private func makePlan() -> InstallPlan {
        let filterAction = InstallAction(
            id: "filter-action",
            kind: .installFilter,
            title: "安装过滤器",
            details: "测试用",
            targetPath: DriverResourceIntegrity.expectedFilterInstallPath,
            expectedSHA256: DriverResourceIntegrity.expectedFilterSHA256,
            existingSHA256: nil,
            requiresBackup: false
        )
        let queueAction = InstallAction(
            id: "queue-action",
            kind: .createQueue,
            title: "创建队列",
            details: "测试用",
            targetPath: nil,
            expectedSHA256: nil,
            existingSHA256: nil,
            requiresBackup: false,
            queueConfiguration: makeQueueConfiguration()
        )

        return InstallPlan(
            id: UUID(),
            driverID: DriverResourceIntegrity.expectedDriverID,
            driverName: "HP Laser 102w",
            createdAt: Date(),
            expiresAt: Date().addingTimeInterval(60),
            riskLevel: .low,
            summary: "模块 10 只读验证测试",
            actions: [filterAction, queueAction]
        )
    }

    private func makeHashProvider(
        filterHash: String = DriverResourceIntegrity.expectedFilterSHA256,
        ppdHash: String = DriverResourceIntegrity.expectedPPDSHA256
    ) -> (URL) -> String? {
        { url in
            url.lastPathComponent == "rastertoqpdl" ? filterHash : ppdHash
        }
    }

    private func makeGoodRunner(
        queueName: String = PostInstallVerifierTests.queueName,
        uri: String = PostInstallVerifierTests.deviceURI
    ) -> MockRunner {
        MockRunner { _, arguments in
            if arguments == ["-r"] {
                return CUPSCommandResult(
                    exitCode: 0,
                    stdout: "scheduler is running",
                    stderr: ""
                )
            }
            if arguments == ["-p", queueName] {
                return CUPSCommandResult(
                    exitCode: 0,
                    stdout: "printer \(queueName) is idle",
                    stderr: ""
                )
            }
            if arguments == ["-p", queueName, "-l"] {
                return CUPSCommandResult(
                    exitCode: 0,
                    stdout: "printer \(queueName) is idle, enabled since Mon 01 Jan 2024",
                    stderr: ""
                )
            }
            if arguments == ["-v", queueName] {
                return CUPSCommandResult(
                    exitCode: 0,
                    stdout: "device for \(queueName): \(uri)",
                    stderr: ""
                )
            }
            return CUPSCommandResult(
                exitCode: 1,
                stdout: "",
                stderr: "unexpected read-only arguments"
            )
        }
    }

    private func item(
        _ id: String,
        in report: PostInstallVerificationReport
    ) -> PostInstallCheckItem? {
        report.items.first { $0.id == id }
    }

    private func mismatchedHash(_ expected: String) -> String {
        String(repeating: "0", count: 64) == expected
            ? String(repeating: "1", count: 64)
            : String(repeating: "0", count: 64)
    }

    // MARK: - 1. 整体成功

    func testAllKeyChecksPassWhenSystemStateMatchesPlan() {
        let runner = makeGoodRunner()

        let report = PostInstallVerifier.verify(
            plan: makePlan(),
            configuration: makeSnapshot(),
            runner: runner.run,
            hashProvider: makeHashProvider()
        )

        XCTAssertTrue(report.succeeded)
        XCTAssertTrue(report.canConclude)
        XCTAssertEqual(report.overallStatus, .passed)

        for id in [
            "postInstall.filter.hash",
            "postInstall.ppd.hash",
            "postInstall.queue.exists",
            "postInstall.queue.deviceURI",
            "postInstall.queue.enabled",
            "postInstall.cups.scheduler"
        ] {
            XCTAssertEqual(item(id, in: report)?.status, .passed, "\(id) 应为 passed")
        }

        XCTAssertEqual(
            item("postInstall.printer.connection", in: report)?.status,
            .unableToCheck,
            "不做主动 IPP 探测"
        )
        XCTAssertTrue(
            report.items.contains {
                $0.summary.contains("不声称真实打印成功")
            }
        )
    }

    // MARK: - 2. Filter 不符

    func testFilterHashMismatchFailsAndNeverWrites() {
        let runner = makeGoodRunner()
        let wrongHash = mismatchedHash(
            DriverResourceIntegrity.expectedFilterSHA256
        )

        let report = PostInstallVerifier.verify(
            plan: makePlan(),
            configuration: makeSnapshot(),
            runner: runner.run,
            hashProvider: makeHashProvider(filterHash: wrongHash)
        )

        XCTAssertEqual(
            item("postInstall.filter.hash", in: report)?.status,
            .failed
        )
        XCTAssertFalse(report.succeeded)
        XCTAssertTrue(report.canConclude)
        XCTAssertFalse(
            runner.calls.contains {
                $0.launchPath.contains("lpadmin")
                    || $0.arguments.contains { $0.contains("lpadmin") }
            }
        )
    }

    // MARK: - 3. 队列缺失

    func testMissingQueueProducesDefinitiveFailure() {
        let queueName = PostInstallVerifierTests.queueName
        let runner = MockRunner { _, arguments in
            if arguments == ["-p", queueName] {
                return CUPSCommandResult(
                    exitCode: 1,
                    stdout: "lpstat: Unknown destination \(queueName)!",
                    stderr: ""
                )
            }
            if arguments == ["-r"] {
                return CUPSCommandResult(exitCode: 0, stdout: "scheduler is running", stderr: "")
            }
            if arguments == ["-v", queueName] {
                return CUPSCommandResult(exitCode: 1, stdout: "", stderr: "not found")
            }
            if arguments == ["-p", queueName, "-l"] {
                return CUPSCommandResult(exitCode: 1, stdout: "", stderr: "not found")
            }
            return CUPSCommandResult(exitCode: 1, stdout: "", stderr: "unexpected")
        }

        let report = PostInstallVerifier.verify(
            plan: makePlan(),
            configuration: makeSnapshot(),
            runner: runner.run,
            hashProvider: makeHashProvider()
        )

        XCTAssertEqual(
            item("postInstall.queue.exists", in: report)?.status,
            .failed
        )
        XCTAssertFalse(report.succeeded)
        XCTAssertTrue(report.canConclude)
    }

    // MARK: - 4. URI 不一致

    func testDeviceURIMismatchDoesNotClaimSuccess() {
        let runner = makeGoodRunner(
            uri: "ipp://other-printer.local:631/ipp/print"
        )

        let report = PostInstallVerifier.verify(
            plan: makePlan(),
            configuration: makeSnapshot(),
            runner: runner.run,
            hashProvider: makeHashProvider()
        )

        let uriItem = item("postInstall.queue.deviceURI", in: report)
        XCTAssertTrue(
            uriItem?.status == .failed || uriItem?.status == .warning,
            "URI 不一致必须被记录"
        )
        XCTAssertFalse(report.succeeded)
        XCTAssertTrue(
            uriItem?.summary.contains("不一致") == true,
            "必须明确记录 URI 不一致"
        )
        XCTAssertTrue(
            report.items.contains { $0.summary.contains("不声称真实打印成功") }
        )
    }

    // MARK: - 5. 无法确认

    func testQueryFailureIsInconclusiveNotFailure() {
        let runner = MockRunner { _, _ in
            throw RunnerFailure.unavailable
        }

        let report = PostInstallVerifier.verify(
            plan: makePlan(),
            configuration: makeSnapshot(),
            runner: runner.run,
            hashProvider: makeHashProvider()
        )

        XCTAssertFalse(report.succeeded)
        XCTAssertFalse(report.canConclude)
        XCTAssertEqual(report.overallStatus, .unableToCheck)
        XCTAssertFalse(
            report.items.contains {
                $0.status == .failed || $0.status == .blocked
            },
            "查询失败不得伪装成明确的失败结论"
        )
    }

    // MARK: - 6. 只读保证

    func testRunnerOnlyReceivesWhitelistedReadOnlyLPStatArguments() {
        let runner = makeGoodRunner()
        let queueName = PostInstallVerifierTests.queueName

        _ = PostInstallVerifier.verify(
            plan: makePlan(),
            configuration: makeSnapshot(),
            runner: runner.run,
            hashProvider: makeHashProvider()
        )

        XCTAssertFalse(runner.calls.isEmpty)
        for call in runner.calls {
            XCTAssertEqual(call.launchPath, CUPSQueueConfigurator.lpstatPath)
            XCTAssertFalse(call.launchPath.contains("lpadmin"))
            XCTAssertFalse(call.arguments.contains { $0.contains("lpadmin") })

            let whitelist: [[String]] = [
                ["-r"],
                ["-p", queueName],
                ["-p", queueName, "-l"],
                ["-v", queueName]
            ]
            XCTAssertTrue(
                whitelist.contains(call.arguments),
                "出现非白名单只读参数：\(call.arguments)"
            )
        }
    }

    // MARK: - 7. PPD hash 差异保守处理

    func testPPDHashMismatchIsWarningAndNeverOverwrites() {
        let runner = makeGoodRunner()
        let wrongHash = mismatchedHash(
            DriverResourceIntegrity.expectedPPDSHA256
        )

        let report = PostInstallVerifier.verify(
            plan: makePlan(),
            configuration: makeSnapshot(),
            runner: runner.run,
            hashProvider: makeHashProvider(ppdHash: wrongHash)
        )

        let ppdItem = item("postInstall.ppd.hash", in: report)
        XCTAssertEqual(ppdItem?.status, .warning)
        XCTAssertTrue(
            ppdItem?.summary.contains("不覆盖") == true,
            "必须明确记录不覆盖正式队列 PPD"
        )
        XCTAssertFalse(
            runner.calls.contains {
                $0.launchPath.contains("lpadmin")
                    || $0.arguments.contains { $0.contains("lpadmin") }
            }
        )
    }
}
