import XCTest
import Foundation

final class DriverInstallPreflightTests: XCTestCase {

    func testNonRootReadOnlyPreflightCanProduceInstallPlan() throws {
        let configuration = makeConfiguration()
        let report = DriverInstallPreflight.run(
            configuration: configuration,
            snapshot: makeSnapshot(configuration: configuration)
        )

        let rootItem = try XCTUnwrap(
            report.items.first(where: { $0.id == "helper.root" })
        )
        XCTAssertEqual(rootItem.status, .info)
        XCTAssertTrue(rootItem.summary.contains("不需要 root"))

        XCTAssertTrue(report.canProceed)
        let plan = try XCTUnwrap(report.plan)
        XCTAssertTrue(plan.actions.contains(where: { $0.kind == .installFilter }))
        XCTAssertTrue(plan.actions.contains(where: { $0.kind == .createQueue }))
        XCTAssertEqual(plan.printerConfiguration, configuration)
    }

    func testBlockedSnapshotDoesNotProduceInstallPlan() throws {
        let configuration = makeConfiguration()
        let report = DriverInstallPreflight.run(
            configuration: configuration,
            snapshot: makeSnapshot(configuration: configuration, canProducePlan: false)
        )

        let rootItem = try XCTUnwrap(
            report.items.first(where: { $0.id == "helper.root" })
        )
        XCTAssertEqual(rootItem.status, .info)
        XCTAssertFalse(report.canProceed)
        XCTAssertNil(report.plan)
    }

    func testPlanMatchingUsesWireFieldsInsteadOfAppSideIdentifier() throws {
        let configuration = makeConfiguration()
        let report = DriverInstallPreflight.run(
            configuration: configuration,
            snapshot: makeSnapshot(configuration: configuration)
        )
        let plan = try XCTUnwrap(report.plan)
        let equivalentConfiguration = InstallConfigurationSnapshot(
            id: UUID(),
            displayName: configuration.displayName,
            queueName: configuration.queueName,
            deviceURI: configuration.deviceURI,
            changeToken: configuration.changeToken,
            connectionState: configuration.connectionState,
            printerUUID: configuration.printerUUID
        )

        XCTAssertTrue(plan.matches(configuration: equivalentConfiguration))
    }

    func testPlanMatchingRejectsChangedWireConfiguration() throws {
        let configuration = makeConfiguration()
        let report = DriverInstallPreflight.run(
            configuration: configuration,
            snapshot: makeSnapshot(configuration: configuration)
        )
        let plan = try XCTUnwrap(report.plan)
        let changedConfiguration = InstallConfigurationSnapshot(
            id: configuration.id,
            displayName: configuration.displayName,
            queueName: configuration.queueName,
            deviceURI: configuration.deviceURI,
            changeToken: configuration.changeToken + "-changed",
            connectionState: configuration.connectionState,
            printerUUID: configuration.printerUUID
        )

        XCTAssertFalse(plan.matches(configuration: changedConfiguration))
    }

    func testMissingConnectionConfirmationBlocksPlan() throws {
        let configuration = makeConfiguration()
        let report = DriverInstallPreflight.run(
            configuration: configuration,
            snapshot: makeSnapshot(
                configuration: configuration,
                printerConnection: .notChecked
            )
        )

        let connectionItem = try XCTUnwrap(
            report.items.first(where: { $0.id == "printer.connection" })
        )
        XCTAssertEqual(connectionItem.status, .blocked)
        XCTAssertEqual(connectionItem.summary, "等待 IPP 检测")
        XCTAssertFalse(report.canProceed)
        XCTAssertNil(report.plan)
        XCTAssertTrue(report.blockingSummary.contains("打印机连接与型号"))
    }

    func testFilterRepairForExistingQueueIsRecognizedAsRestorePlan() throws {
        let configuration = makeConfiguration()
        let queue = InstallQueueConfiguration(
            queueName: configuration.queueName,
            deviceURI: configuration.deviceURI,
            displayName: configuration.displayName,
            ppdSourcePath: nil,
            ppdSHA256: nil,
            cupsFilterPath: DriverResourceIntegrity.expectedFilterInstallPath
        )
        let plan = InstallPlan(
            id: UUID(),
            driverID: DriverResourceIntegrity.expectedDriverID,
            driverName: "HP Laser 102w",
            createdAt: Date(),
            expiresAt: Date().addingTimeInterval(60),
            riskLevel: .low,
            summary: "恢复现有队列的缺失过滤器",
            actions: [
                InstallAction(
                    id: "filter.install",
                    kind: .installFilter,
                    title: "安装打印过滤器",
                    details: "",
                    targetPath: DriverResourceIntegrity.expectedFilterInstallPath,
                    expectedSHA256: DriverResourceIntegrity.expectedFilterSHA256,
                    existingSHA256: nil,
                    requiresBackup: false
                ),
                InstallAction(
                    id: "queue.preserve",
                    kind: .preserveExistingQueue,
                    title: "保留现有 CUPS 队列",
                    details: "",
                    targetPath: nil,
                    expectedSHA256: nil,
                    existingSHA256: nil,
                    requiresBackup: false,
                    queueConfiguration: queue
                )
            ],
            printerConfiguration: configuration
        )

        XCTAssertTrue(plan.installsMissingFilter)
        XCTAssertTrue(plan.restoresFilterForExistingQueue)
        XCTAssertFalse(plan.installsFilterAndCreatesQueue)
        XCTAssertTrue(plan.actions.contains { $0.kind == .preserveExistingQueue })
    }

    func testFilterRepairWithoutExistingQueueIsNotMisreportedAsRestore() throws {
        let configuration = makeConfiguration()
        let report = DriverInstallPreflight.run(
            configuration: configuration,
            snapshot: makeSnapshot(configuration: configuration)
        )

        let plan = try XCTUnwrap(report.plan)
        XCTAssertTrue(plan.installsMissingFilter)
        XCTAssertFalse(plan.restoresFilterForExistingQueue)
        XCTAssertTrue(plan.installsFilterAndCreatesQueue)
    }

    func testBlockingSummaryLimitsVisibleItemsAndReportsRemainder() {
        let report = InstallPreflightReport(
            generatedAt: Date(),
            overallStatus: .blocked,
            canProceed: false,
            items: [
                InstallPreflightItem(
                    id: "a", title: "项目 A", status: .blocked,
                    summary: "原因 A", details: "", expected: nil, actual: nil
                ),
                InstallPreflightItem(
                    id: "b", title: "项目 B", status: .failed,
                    summary: "原因 B", details: "", expected: nil, actual: nil
                ),
                InstallPreflightItem(
                    id: "c", title: "项目 C", status: .unableToCheck,
                    summary: "原因 C", details: "", expected: nil, actual: nil
                ),
                InstallPreflightItem(
                    id: "d", title: "项目 D", status: .blocked,
                    summary: "原因 D", details: "", expected: nil, actual: nil
                ),
                InstallPreflightItem(
                    id: "ok", title: "正常项", status: .passed,
                    summary: "通过", details: "", expected: nil, actual: nil
                )
            ],
            plan: nil
        )

        XCTAssertEqual(
            report.blockingSummary,
            "项目 A：原因 A；项目 B：原因 B；项目 C：原因 C；另有 1 项未通过"
        )
    }

    private func makeConfiguration() -> InstallConfigurationSnapshot {
        InstallConfigurationSnapshot(
            id: UUID(),
            displayName: "HP Laser 102w",
            queueName: "HP_Laser_102w",
            deviceURI: "ipp://printer.local:631/ipp/print",
            changeToken: "test-token",
            connectionState: .confirmed("HP Laser 102w"),
            printerUUID: nil
        )
    }

    private func makeSnapshot(
        configuration: InstallConfigurationSnapshot,
        canProducePlan: Bool = true,
        printerConnection: PrinterConnectionState? = .confirmed("HP Laser 102w")
    ) -> DetectionSnapshot {
        let driverRoot = "/Library/Printers/HP-Laser-102w/Drivers/HP-Laser-102w"
        let embeddedPPDPath = driverRoot + "/PPD/HP-Laser-102w.ppd"

        return DetectionSnapshot(
            generatedAt: Date(),
            configurationChangeToken: configuration.changeToken,
            driverID: DriverResourceIntegrity.expectedDriverID,
            driverName: "HP Laser 102w",
            macOSVersion: "Version 15.0 (Build 24A000)",
            meetsMinimumMacOS: .success,
            architecture: "arm64",
            helperIsRoot: .failure,
            driverRootResolved: true,
            manifestValid: .success,
            manifestErrors: [],
            embeddedFilter: ResourceInspection(
                path: driverRoot + "/" + DriverResourceIntegrity.expectedFilterPath,
                exists: true,
                isRegularFileWithoutSymlink: true,
                sha256: DriverResourceIntegrity.expectedFilterSHA256,
                expectedSHA256: DriverResourceIntegrity.expectedFilterSHA256,
                matches: .success,
                fileType: "Mach-O 64-bit executable arm64",
                hasExecutableBit: true,
                permissions: 0o755,
                ownershipDescription: "root:wheel"
            ),
            embeddedPPD: ResourceInspection(
                path: embeddedPPDPath,
                exists: true,
                isRegularFileWithoutSymlink: true,
                sha256: DriverResourceIntegrity.expectedPPDSHA256,
                expectedSHA256: DriverResourceIntegrity.expectedPPDSHA256,
                matches: .success,
                fileType: nil,
                hasExecutableBit: nil,
                permissions: 0o644,
                ownershipDescription: "root:wheel"
            ),
            systemFilter: ResourceInspection(
                path: DriverResourceIntegrity.expectedFilterInstallPath,
                exists: false,
                isRegularFileWithoutSymlink: false,
                sha256: nil,
                expectedSHA256: DriverResourceIntegrity.expectedFilterSHA256,
                matches: .failure,
                fileType: nil,
                hasExecutableBit: nil,
                permissions: nil,
                ownershipDescription: nil
            ),
            systemPPD: ResourceInspection(
                path: "/private/etc/cups/ppd/HP_Laser_102w.ppd",
                exists: false,
                isRegularFileWithoutSymlink: false,
                sha256: nil,
                expectedSHA256: DriverResourceIntegrity.expectedPPDSHA256,
                matches: .failure,
                fileType: nil,
                hasExecutableBit: nil,
                permissions: nil,
                ownershipDescription: nil
            ),
            scheduler: .success,
            targetQueueName: configuration.queueName,
            targetQueue: QueueDetection(
                queueName: configuration.queueName,
                ownershipRaw: CUPSQueueOwnership.unmanaged.rawValue,
                exists: .failure,
                enabled: .failure,
                accepting: .failure,
                deviceURI: nil,
                ppdPath: "",
                ppdExists: false,
                ppdDetails: nil,
                missingFilterPaths: [],
                duplicateQueueNames: [],
                detail: "test queue missing"
            ),
            allQueues: [],
            recoveryStatus: .noPendingTransaction,
            gateStatus: .blockedRecoveryProtectionIncomplete,
            canProducePlan: canProducePlan,
            blockingReasons: canProducePlan ? [] : ["test blocker"],
            unknownReasons: [],
            schedulerDetail: "scheduler is running",
            queueDetail: "test queue missing",
            queueAcceptingDetail: "",
            queueEnumeration: .success,
            embeddedPPDConfiguration: [:],
            systemPPDConfiguration: [:],
            targetDirectoryStatus: .success,
            targetDirectoryDetail: "directory is safe",
            systemFilterIdentity: nil,
            printerConnection: printerConnection,
            bundledDriverVersion: "1.0.0"
        )
    }
}
