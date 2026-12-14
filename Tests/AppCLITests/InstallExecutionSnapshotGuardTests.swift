import XCTest

final class InstallExecutionSnapshotGuardTests: XCTestCase {

    func testConfirmedConnectionMatchesPreflightPlan() throws {
        let snapshot = makeConfiguration(connectionState: .confirmed("HP Laser 102w"))
        let plan = try makePlan(configuration: snapshot)

        XCTAssertNoThrow(
            try InstallExecutionSnapshotGuard.validate(plan: plan, snapshot: snapshot)
        )
    }

    func testMissingConnectionStateIsRejectedBeforeAuthorization() {
        let snapshot = makeConfiguration(connectionState: nil)
        let plan = makePlanWithoutValidation(configuration: snapshot)

        assertValidationError(
            .connectionNotConfirmed("尚未检测打印机连接"),
            plan: plan,
            snapshot: snapshot
        )
    }

    func testUnconfirmedConnectionStateIsRejectedBeforeAuthorization() {
        let snapshot = makeConfiguration(connectionState: .modelMismatch("Other Printer"))
        let plan = makePlanWithoutValidation(configuration: snapshot)

        assertValidationError(
            .connectionNotConfirmed("IPP 查询成功，但返回型号不是 HP Laser 102w：Other Printer"),
            plan: plan,
            snapshot: snapshot
        )
    }

    func testChangedConfigurationIsRejectedBeforeAuthorization() throws {
        let planned = makeConfiguration(connectionState: .confirmed("HP Laser 102w"))
        let changed = InstallConfigurationSnapshot(
            id: planned.id,
            displayName: planned.displayName,
            queueName: planned.queueName,
            deviceURI: "ipp://another-host.local.:631/ipp/print",
            changeToken: planned.changeToken,
            connectionState: .confirmed("HP Laser 102w"),
            printerUUID: planned.printerUUID
        )
        let plan = try makePlan(configuration: planned)

        assertValidationError(
            .configurationChanged,
            plan: plan,
            snapshot: changed
        )
    }

    func testExpiredPlanIsRejectedBeforeAuthorization() throws {
        let snapshot = makeConfiguration(connectionState: .confirmed("HP Laser 102w"))
        let plan = try makePlan(
            configuration: snapshot,
            createdAt: Date(timeIntervalSince1970: 100),
            expiresAt: Date(timeIntervalSince1970: 200)
        )

        assertValidationError(
            .planExpired,
            plan: plan,
            snapshot: snapshot,
            now: Date(timeIntervalSince1970: 201)
        )
    }

    private func assertValidationError(
        _ expected: InstallExecutionSnapshotError,
        plan: InstallPlan,
        snapshot: InstallConfigurationSnapshot,
        now: Date = Date()
    ) {
        do {
            try InstallExecutionSnapshotGuard.validate(
                plan: plan,
                snapshot: snapshot,
                now: now
            )
            XCTFail("预期在执行前拒绝")
        } catch let error as InstallExecutionSnapshotError {
            XCTAssertEqual(error, expected)
        } catch {
            XCTFail("错误类型不符：\(error)")
        }
    }

    private func makeConfiguration(
        connectionState: PrinterConnectionState?
    ) -> InstallConfigurationSnapshot {
        InstallConfigurationSnapshot(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            displayName: "HP Laser 102w (19:8B:AE)",
            queueName: "HP_Laser_102w_19_8B_AE",
            deviceURI: "ipp://HPF8EDFC198BAE.local.:631/ipp/print",
            changeToken: "token-1",
            connectionState: connectionState,
            printerUUID: UUID(uuidString: "16A65700-007C-1000-BB49-F8EDFC198BAE")!
        )
    }

    private func makePlan(
        configuration: InstallConfigurationSnapshot,
        createdAt: Date = Date(),
        expiresAt: Date? = nil
    ) throws -> InstallPlan {
        let plan = makePlanWithoutValidation(
            configuration: configuration,
            createdAt: createdAt,
            expiresAt: expiresAt ?? createdAt.addingTimeInterval(600)
        )
        XCTAssertTrue(plan.keepsFilterForQueueConfiguration)
        return plan
    }

    private func makePlanWithoutValidation(
        configuration: InstallConfigurationSnapshot,
        createdAt: Date = Date(),
        expiresAt: Date? = nil
    ) -> InstallPlan {
        let queue = InstallQueueConfiguration(
            queueName: configuration.queueName,
            deviceURI: configuration.deviceURI,
            displayName: configuration.displayName,
            ppdSourcePath: "/fixture.ppd",
            ppdSHA256: DriverResourceIntegrity.expectedPPDSHA256,
            cupsFilterPath: DriverResourceIntegrity.expectedFilterInstallPath
        )
        return InstallPlan(
            id: UUID(),
            driverID: DriverResourceIntegrity.expectedDriverID,
            driverName: "HP Laser 102w",
            createdAt: createdAt,
            expiresAt: expiresAt ?? createdAt.addingTimeInterval(600),
            riskLevel: .low,
            summary: "执行快照契约测试",
            actions: [
                InstallAction(
                    id: "keep", kind: .keepExistingFilter,
                    title: "保留过滤器", details: "",
                    targetPath: DriverResourceIntegrity.expectedFilterInstallPath,
                    expectedSHA256: DriverResourceIntegrity.expectedFilterSHA256,
                    existingSHA256: DriverResourceIntegrity.expectedFilterSHA256,
                    requiresBackup: false
                ),
                InstallAction(
                    id: "create", kind: .createQueue,
                    title: "创建队列", details: "",
                    targetPath: nil, expectedSHA256: nil, existingSHA256: nil,
                    requiresBackup: false, queueConfiguration: queue
                )
            ],
            printerConfiguration: configuration
        )
    }
}
