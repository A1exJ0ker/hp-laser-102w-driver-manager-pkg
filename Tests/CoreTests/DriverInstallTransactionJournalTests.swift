import XCTest
import Foundation
import Darwin

final class DriverInstallTransactionJournalTests: XCTestCase {

    func testClearFailurePreservesCompletedJournalAndSucceededRegistry() throws {
        // chmod 无法可靠限制 root，因此跳过 root 环境。
        guard geteuid() != 0 else {
            throw XCTSkip("This permission test requires a non-root process.")
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)

        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )

        defer {
            _ = chmod(directory.path, 0o700)
            try? FileManager.default.removeItem(at: directory)
        }

        XCTAssertEqual(chmod(directory.path, 0o700), 0)

        let journal = DriverInstallTransactionJournal(
            directoryPath: directory.path,
            expectedOwner: getuid(),
            expectedGroup: getgid()
        )

        let registry = InstallPlanRegistry()
        let plan = InstallPlan(
            id: UUID(),
            driverID: "hp-laser-102w",
            driverName: "HP Laser 102w",
            createdAt: Date(),
            expiresAt: Date().addingTimeInterval(60),
            riskLevel: .low,
            summary: "Journal cleanup failure test",
            actions: []
        )

        let hash = String(repeating: "a", count: 64)

        try registry.store(plan)
        _ = try registry.beginExecution(for: plan.id)

        try journal.begin(planID: plan.id)
        try journal.setAction(
            planID: plan.id,
            actionKind: "keepExistingFilter",
            targetPath: "/private/tmp/test-filter",
            expectedSHA256: hash,
            existingSHA256: hash,
            backupPath: nil
        )
        try journal.advance(planID: plan.id, to: .completed)
        try registry.finishExecution(for: plan.id, with: .succeeded)

        // 目录仍可读取，但没有写权限，unlinkat 应失败。
        XCTAssertEqual(chmod(directory.path, 0o500), 0)

        XCTAssertThrowsError(
            try journal.clear(planID: plan.id)
        )

        XCTAssertEqual(
            registry.status(for: plan.id),
            .succeeded
        )

        let snapshot = try journal.loadSnapshot()
        XCTAssertEqual(snapshot?.planID, plan.id)
        XCTAssertEqual(snapshot?.phase, .completed)
    }
}
