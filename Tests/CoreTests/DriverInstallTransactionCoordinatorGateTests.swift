import XCTest
import Foundation

final class DriverInstallTransactionCoordinatorGateTests: XCTestCase {

    func testDiagnosticExportKeepsCheckResultsWithoutRawValues() throws {
        let credential = "ipp://user:secret@printer.local/ipp/print"
        let item = DiagnosticItem(
            id: "cups.queue.device", title: "设备地址", status: .warning,
            summary: credential, details: credential, expected: credential,
            actual: credential, impact: credential, recommendation: credential
        )
        let report = DiagnosticReport(
            generatedAt: Date(), overallStatus: .warning, items: [item],
            bundledDriverVersion: "SpliX 2.0.2"
        ).forExport()
        let data = try JSONEncoder().encode(report)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("secret"))
        XCTAssertEqual(report.items.first?.id, item.id)
        XCTAssertEqual(report.items.first?.status, item.status)
        XCTAssertEqual(report.bundledDriverVersion, "SpliX 2.0.2")
    }

    func testQueueConfigurationScopeRequiresKeepingFilterAndOneQueueAction() {
        let queue = InstallQueueConfiguration(
            queueName: "Fixture", deviceURI: "ipp://fixture.local/ipp/print",
            displayName: "Fixture", ppdSourcePath: "/fixture.ppd",
            ppdSHA256: "", cupsFilterPath: "/fixture-filter"
        )
        func action(_ kind: InstallActionKind, queue: InstallQueueConfiguration? = nil) -> InstallAction {
            InstallAction(
                id: kind.rawValue, kind: kind, title: "", details: "",
                targetPath: nil, expectedSHA256: nil, existingSHA256: nil,
                requiresBackup: false, queueConfiguration: queue
            )
        }
        func makePlan(_ actions: [InstallAction]) -> InstallPlan {
            InstallPlan(
                id: UUID(), driverID: "hp-laser-102w", driverName: "Fixture",
                createdAt: Date(), expiresAt: Date().addingTimeInterval(60),
                riskLevel: .low, summary: "", actions: actions
            )
        }
        func isEligible(_ actions: [InstallAction]) -> Bool {
            makePlan(actions).keepsFilterForQueueConfiguration
        }

        let keep = action(.keepExistingFilter)
        let create = action(.createQueue, queue: queue)
        let preserve = action(.preserveExistingQueue, queue: queue)
        XCTAssertTrue(isEligible([keep, create]))
        XCTAssertTrue(isEligible([keep, preserve]))
        XCTAssertFalse(isEligible([action(.installFilter), create]))
        XCTAssertFalse(isEligible([action(.replaceFilter), create]))
        XCTAssertFalse(isEligible([keep, action(.createQueue)]))
        XCTAssertFalse(isEligible([keep, preserve, action(.manualReview, queue: queue)]))

        let install = action(.installFilter)
        var gate = InstallExecutionGateReport(
            generatedAt: Date(), canExecute: true, status: .readyForQueueConfiguration,
            reason: "", recoveryReport: nil
        )
        XCTAssertTrue(gate.allows(makePlan([keep, create])))
        XCTAssertFalse(gate.allows(makePlan([install, create])))
        gate.supportsFirstInstall = true
        XCTAssertTrue(gate.allows(makePlan([install, create])))
        XCTAssertFalse(gate.allows(makePlan([install, preserve])))
        XCTAssertFalse(gate.allows(makePlan([action(.replaceFilter), preserve])))
        XCTAssertFalse(gate.allows(makePlan([install, create, action(.manualReview)])))
        gate.supportsFilterRepair = true
        XCTAssertTrue(gate.allows(makePlan([install, preserve])))
        XCTAssertFalse(gate.allows(makePlan([install, action(.preserveExistingQueue)])))
        XCTAssertFalse(gate.allows(makePlan([install, preserve, action(.manualReview)])))
        XCTAssertFalse(gate.allows(makePlan([action(.replaceFilter), preserve])))
        let replace = action(.replaceFilter)
        gate.supportsFilterUpgrade = true
        XCTAssertTrue(gate.allows(makePlan([replace, preserve])))
        XCTAssertFalse(gate.allows(makePlan([replace, create])))
        XCTAssertFalse(gate.allows(makePlan([replace, preserve, action(.manualReview)])))
        let blocked = InstallExecutionGateReport(
            generatedAt: Date(), canExecute: false, status: .blockedRecoveryProtectionIncomplete,
            reason: "", recoveryReport: nil, supportsFirstInstall: true, supportsFilterRepair: true,
            supportsFilterUpgrade: true
        )
        XCTAssertFalse(blocked.allows(makePlan([install, create])))
        XCTAssertFalse(blocked.allows(makePlan([install, preserve])))
        XCTAssertFalse(blocked.allows(makePlan([replace, preserve])))
    }

    func testRecoveryGateRejectsExecutionBeforePlanIsClaimed() throws {
        let registry = InstallPlanRegistry()

        let plan = InstallPlan(
            id: UUID(),
            driverID: "hp-laser-102w",
            driverName: "HP Laser 102w",
            createdAt: Date(),
            expiresAt: Date().addingTimeInterval(60),
            riskLevel: .low,
            summary: "Recovery gate test",
            actions: []
        )

        try registry.store(plan)

        var gateCheckCount = 0

        let coordinator = DriverInstallTransactionCoordinator(
            registry: registry,
            recoveryReportProvider: {
                gateCheckCount += 1
                return DriverInstallRecoveryReport(
                    generatedAt: Date(),
                    status: .noPendingTransaction,
                    planID: nil,
                    phase: nil,
                    targetPath: nil,
                    reason: "恢复保护尚未完成",
                    canExecute: false
                )
            }
        )

        XCTAssertThrowsError(
            try coordinator.execute(planID: plan.id)
        ) { error in
            guard let transactionError = error as? DriverInstallTransactionError else {
                return XCTFail("错误类型不正确：\\(error)")
            }

            if case .recoveryProtectionIncomplete = transactionError {
                return
            }

            XCTFail("预期 recoveryProtectionIncomplete")
        }

        XCTAssertEqual(gateCheckCount, 1)
        XCTAssertEqual(
            registry.status(for: plan.id),
            .pending,
            "门禁拒绝后计划必须仍然保持 pending，不能被领取或消耗"
        )
    }

    func testTranslatedRecoveryGateAllowsCoordinatorToClaimPlan() throws {
        let registry = InstallPlanRegistry()
        let plan = InstallPlan(
            id: UUID(),
            driverID: "hp-laser-102w",
            driverName: "HP Laser 102w",
            createdAt: Date(),
            expiresAt: Date().addingTimeInterval(60),
            riskLevel: .low,
            summary: "Translated recovery gate test",
            actions: []
        )
        try registry.store(plan)

        let rawAudit = DriverInstallRecoveryReport(
            generatedAt: Date(),
            status: .noPendingTransaction,
            planID: nil,
            phase: nil,
            targetPath: nil,
            reason: "未发现事务日志",
            canExecute: false
        )
        let coordinator = DriverInstallTransactionCoordinator(
            registry: registry,
            recoveryReportProvider: { rawAudit.executionGateReport }
        )

        XCTAssertThrowsError(try coordinator.execute(planID: plan.id)) { error in
            XCTAssertFalse(error is DriverInstallTransactionError)
            guard case DriverInstallExecutorError.invalidActions = error else {
                return XCTFail("预期计划被领取后因空动作失败，实际为 \(error)")
            }
        }

        XCTAssertEqual(
            registry.status(for: plan.id),
            .failed,
            "转换后的恢复门禁应允许协调器领取计划"
        )
    }
}
