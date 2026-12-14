import XCTest
import Foundation

final class InstallPlanRegistryTests: XCTestCase {

    private func makePlan(
        expiresAt: Date = Date().addingTimeInterval(60)
    ) -> InstallPlan {
        InstallPlan(
            id: UUID(),
            driverID: "hp-laser-102w",
            driverName: "HP Laser 102w",
            createdAt: Date(),
            expiresAt: expiresAt,
            riskLevel: .low,
            summary: "Registry unit test",
            actions: []
        )
    }

    func testNormalExecutionLifecycle() throws {
        let registry = InstallPlanRegistry()
        let plan = makePlan()

        try registry.store(plan)

        XCTAssertEqual(registry.status(for: plan.id), .pending)
        XCTAssertTrue(registry.contains(plan.id))

        let claimedPlan = try registry.beginExecution(for: plan.id)
        XCTAssertEqual(claimedPlan.id, plan.id)
        XCTAssertEqual(registry.status(for: plan.id), .executing)
        XCTAssertFalse(registry.contains(plan.id))

        try registry.finishExecution(for: plan.id, with: .succeeded)

        XCTAssertEqual(registry.status(for: plan.id), .succeeded)

        XCTAssertThrowsError(
            try registry.beginExecution(for: plan.id)
        ) { error in
            guard let registryError = error as? InstallPlanRegistryError,
                  case .alreadyConsumed = registryError else {
                return XCTFail("Expected alreadyConsumed, got \(error)")
            }
        }
    }

    func testExpiredPlanCannotBeClaimed() throws {
        let registry = InstallPlanRegistry()
        let plan = makePlan(expiresAt: Date().addingTimeInterval(-1))

        XCTAssertThrowsError(try registry.store(plan)) { error in
            guard let registryError = error as? InstallPlanRegistryError,
                  case .expired = registryError else {
                return XCTFail("Expected expired, got \(error)")
            }
        }

        XCTAssertNil(registry.status(for: plan.id))
        XCTAssertFalse(registry.contains(plan.id))
    }

    func testExpiredPendingPlanIsMarkedExpired() throws {
        let registry = InstallPlanRegistry()
        let plan = makePlan(expiresAt: Date().addingTimeInterval(0.05))

        try registry.store(plan)
        Thread.sleep(forTimeInterval: 0.1)

        XCTAssertEqual(registry.status(for: plan.id), .expired)
        XCTAssertFalse(registry.contains(plan.id))
    }

    func testExecutingPlanCannotBeClaimedAgain() throws {
        let registry = InstallPlanRegistry()
        let plan = makePlan()

        try registry.store(plan)
        _ = try registry.beginExecution(for: plan.id)

        XCTAssertThrowsError(
            try registry.beginExecution(for: plan.id)
        ) { error in
            guard let registryError = error as? InstallPlanRegistryError,
                  case .alreadyExecuting = registryError else {
                return XCTFail("Expected alreadyExecuting, got \(error)")
            }
        }
    }

    func testConcurrentClaimsOnlyAllowOneWinner() throws {
        let registry = InstallPlanRegistry()
        let plan = makePlan()
        let counter = ConcurrentResultCounter()

        try registry.store(plan)

        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            do {
                _ = try registry.beginExecution(for: plan.id)
                counter.recordSuccess()
            } catch {
                counter.recordRejection()
            }
        }

        let result = counter.snapshot

        XCTAssertEqual(result.successes, 1)
        XCTAssertEqual(result.rejections, 31)
        XCTAssertEqual(registry.status(for: plan.id), .executing)
    }

    func testInvalidFinalStatusesAreRejected() throws {
        let registry = InstallPlanRegistry()
        let plan = makePlan()

        try registry.store(plan)

        XCTAssertThrowsError(
            try registry.finishExecution(for: plan.id, with: .pending)
        ) { error in
            guard let registryError = error as? InstallPlanRegistryError,
                  case .invalidFinalStatus = registryError else {
                return XCTFail("Expected invalidFinalStatus, got \(error)")
            }
        }

        XCTAssertThrowsError(
            try registry.finishExecution(for: plan.id, with: .executing)
        ) { error in
            guard let registryError = error as? InstallPlanRegistryError,
                  case .invalidFinalStatus = registryError else {
                return XCTFail("Expected invalidFinalStatus, got \(error)")
            }
        }

        XCTAssertThrowsError(
            try registry.finishExecution(for: plan.id, with: .succeeded)
        ) { error in
            guard let registryError = error as? InstallPlanRegistryError,
                  case .invalidTransition = registryError else {
                return XCTFail("Expected invalidTransition, got \(error)")
            }
        }

        XCTAssertEqual(registry.status(for: plan.id), .pending)
    }

    func testAllTerminalStatusesPreventFurtherClaims() throws {
        let registry = InstallPlanRegistry()
        let terminalStatuses: [InstallPlanExecutionStatus] = [
            .succeeded,
            .failed,
            .rolledBack,
            .recoveryFailed
        ]

        for terminalStatus in terminalStatuses {
            let plan = makePlan()
            try registry.store(plan)
            _ = try registry.beginExecution(for: plan.id)
            try registry.finishExecution(
                for: plan.id,
                with: terminalStatus
            )

            XCTAssertEqual(
                registry.status(for: plan.id),
                terminalStatus
            )

            XCTAssertThrowsError(
                try registry.beginExecution(for: plan.id)
            ) { error in
                guard let registryError = error as? InstallPlanRegistryError,
                      case .alreadyConsumed = registryError else {
                    return XCTFail("Expected alreadyConsumed, got \(error)")
                }
            }
        }
    }

    func testUnknownPlanIsRejected() {
        let registry = InstallPlanRegistry()
        let id = UUID()

        XCTAssertNil(registry.status(for: id))
        XCTAssertFalse(registry.contains(id))

        XCTAssertThrowsError(
            try registry.beginExecution(for: id)
        ) { error in
            guard let registryError = error as? InstallPlanRegistryError,
                  case .notFound = registryError else {
                return XCTFail("Expected notFound, got \(error)")
            }
        }
    }

    func testCapacityRejectsNewPlanWhenAllEntriesAreActive() throws {
        let registry = InstallPlanRegistry(maximumCount: 2)
        let first = makePlan()
        let second = makePlan()
        let third = makePlan()

        try registry.store(first)
        try registry.store(second)

        XCTAssertThrowsError(try registry.store(third)) { error in
            guard let registryError = error as? InstallPlanRegistryError,
                  case .capacityExceeded = registryError else {
                return XCTFail("Expected capacityExceeded, got \(error)")
            }
        }

        XCTAssertEqual(registry.status(for: first.id), .pending)
        XCTAssertEqual(registry.status(for: second.id), .pending)
        XCTAssertNil(registry.status(for: third.id))
    }

    func testOldestTerminalEntryIsEvictedBeforePendingEntries() throws {
        let registry = InstallPlanRegistry(maximumCount: 2)
        let completed = makePlan()
        let pending = makePlan()
        let newPlan = makePlan()

        try registry.store(completed)
        _ = try registry.beginExecution(for: completed.id)
        try registry.finishExecution(for: completed.id, with: .succeeded)

        try registry.store(pending)
        try registry.store(newPlan)

        XCTAssertNil(registry.status(for: completed.id))
        XCTAssertEqual(registry.status(for: pending.id), .pending)
        XCTAssertEqual(registry.status(for: newPlan.id), .pending)
    }

    func testExecutingEntryIsNeverEvicted() throws {
        let registry = InstallPlanRegistry(maximumCount: 2)
        let executing = makePlan()
        let pending = makePlan()
        let newPlan = makePlan()

        try registry.store(executing)
        _ = try registry.beginExecution(for: executing.id)
        try registry.store(pending)

        XCTAssertThrowsError(try registry.store(newPlan)) { error in
            guard let registryError = error as? InstallPlanRegistryError,
                  case .capacityExceeded = registryError else {
                return XCTFail("Expected capacityExceeded, got \(error)")
            }
        }

        XCTAssertEqual(registry.status(for: executing.id), .executing)
        XCTAssertEqual(registry.status(for: pending.id), .pending)
    }

    func testExpiredEntryIsRemovedAfterRetentionPeriod() throws {
        let registry = InstallPlanRegistry(
            maximumCount: 2,
            retentionInterval: 0
        )
        let plan = makePlan(expiresAt: Date().addingTimeInterval(0.05))

        try registry.store(plan)
        Thread.sleep(forTimeInterval: 0.1)

        // The first access marks it expired; zero retention removes it.
        XCTAssertNil(registry.status(for: plan.id))

        let replacement = makePlan()
        try registry.store(replacement)
        XCTAssertEqual(registry.status(for: replacement.id), .pending)
    }

    func testDuplicatePlanIDIsRejected() throws {
        let registry = InstallPlanRegistry()
        let plan = makePlan()

        try registry.store(plan)

        XCTAssertThrowsError(try registry.store(plan)) { error in
            guard let registryError = error as? InstallPlanRegistryError,
                  case .duplicatePlan = registryError else {
                return XCTFail("Expected duplicatePlan, got \(error)")
            }
        }

        XCTAssertEqual(registry.status(for: plan.id), .pending)
    }
}

private final class ConcurrentResultCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var successCount = 0
    private var rejectionCount = 0

    func recordSuccess() {
        lock.lock()
        successCount += 1
        lock.unlock()
    }

    func recordRejection() {
        lock.lock()
        rejectionCount += 1
        lock.unlock()
    }

    var snapshot: (successes: Int, rejections: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (successCount, rejectionCount)
    }
}

// MARK: - Driver install executor

final class DriverInstallExecutorTests: XCTestCase {

    private func makePlan(
        driverID: String = DriverResourceIntegrity.expectedDriverID,
        actions: [InstallAction]? = nil
    ) -> InstallPlan {
        let filterAction = InstallAction(
            id: "filter.install",
            kind: .installFilter,
            title: "Install filter",
            details: "Unit test",
            targetPath: DriverResourceIntegrity.expectedFilterInstallPath,
            expectedSHA256: DriverResourceIntegrity.expectedFilterSHA256,
            existingSHA256: nil,
            requiresBackup: false
        )

        return InstallPlan(
            id: UUID(),
            driverID: driverID,
            driverName: "HP Laser 102w",
            createdAt: Date(),
            expiresAt: Date().addingTimeInterval(60),
            riskLevel: .low,
            summary: "Executor unit test",
            actions: actions ?? [filterAction]
        )
    }

    func testClaimsAndValidatesPlanWithoutChangingSystemFiles() throws {
        let registry = InstallPlanRegistry()
        let plan = makePlan()
        try registry.store(plan)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let filterURL = root
            .appendingPathComponent(DriverResourceIntegrity.expectedFilterPath)

        try FileManager.default.createDirectory(
            at: filterURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("test filter".utf8).write(to: filterURL)

        defer {
            try? FileManager.default.removeItem(at: root)
        }

        let executor = DriverInstallExecutor(
            registry: registry,
            resourceRootProvider: { root },
            fileValidator: { FileManager.default.fileExists(atPath: $0.path) },
            hashProvider: { _ in DriverResourceIntegrity.expectedFilterSHA256 },
            targetStateVerifier: { _ in }
        )

        let context = try executor.claimAndValidate(planID: plan.id)

        XCTAssertEqual(context.plan.id, plan.id)
        XCTAssertEqual(context.filterSourceURL, filterURL.standardizedFileURL)
        XCTAssertEqual(registry.status(for: plan.id), .executing)
    }

    func testInvalidDriverMarksPlanFailed() throws {
        let registry = InstallPlanRegistry()
        let plan = makePlan(driverID: "unexpected-driver")
        try registry.store(plan)

        let executor = DriverInstallExecutor(
            registry: registry,
            resourceRootProvider: { nil }
        )

        XCTAssertThrowsError(
            try executor.claimAndValidate(planID: plan.id)
        )

        XCTAssertEqual(registry.status(for: plan.id), .failed)
    }

    func testResourceHashMismatchMarksPlanFailed() throws {
        let registry = InstallPlanRegistry()
        let plan = makePlan()
        try registry.store(plan)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let filterURL = root
            .appendingPathComponent(DriverResourceIntegrity.expectedFilterPath)

        try FileManager.default.createDirectory(
            at: filterURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("test filter".utf8).write(to: filterURL)

        defer {
            try? FileManager.default.removeItem(at: root)
        }

        let executor = DriverInstallExecutor(
            registry: registry,
            resourceRootProvider: { root },
            fileValidator: { FileManager.default.fileExists(atPath: $0.path) },
            hashProvider: { _ in "0000000000000000000000000000000000000000000000000000000000000000" }
        )

        XCTAssertThrowsError(
            try executor.claimAndValidate(planID: plan.id)
        )

        XCTAssertEqual(registry.status(for: plan.id), .failed)
    }
}

// MARK: - Driver install file system

final class DriverInstallFileSystemTests: XCTestCase {

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true
        )
        // macOS 的 /var 是指向 /private/var 的符号链接。
        // 测试使用真实路径，确保测试的是目标目录本身的安全检查。
        let path = url.path
        if path.hasPrefix("/var/") {
            return URL(fileURLWithPath: "/private" + path)
        }
        return url
    }

    func testInspectMissingTarget() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let target = root.appendingPathComponent("filter")

        let result = try DriverInstallFileSystem.inspect(
            path: target.path,
            requireRootOwnership: false
        )

        XCTAssertEqual(result, .missing)
    }

    func testInspectExistingRegularFile() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let target = root.appendingPathComponent("filter")
        try Data("test filter".utf8).write(to: target)

        let result = try DriverInstallFileSystem.inspect(
            path: target.path,
            requireRootOwnership: false
        )

        guard case let .existing(metadata) = result else {
            return XCTFail("Expected existing regular file")
        }

        XCTAssertGreaterThan(metadata.inode, 0)
        XCTAssertEqual(metadata.size, 11)
    }

    func testRejectsSymbolicLinkTarget() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let realFile = root.appendingPathComponent("real-filter")
        let link = root.appendingPathComponent("filter")

        try Data("test".utf8).write(to: realFile)
        try FileManager.default.createSymbolicLink(
            at: link,
            withDestinationURL: realFile
        )

        XCTAssertThrowsError(
            try DriverInstallFileSystem.inspect(
                path: link.path,
                requireRootOwnership: false
            )
        )
    }

    func testRejectsSymbolicLinkParentDirectory() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let realDirectory = root.appendingPathComponent("real")
        let linkedDirectory = root.appendingPathComponent("linked")
        try FileManager.default.createDirectory(
            at: realDirectory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: linkedDirectory,
            withDestinationURL: realDirectory
        )

        let target = linkedDirectory.appendingPathComponent("filter")

        XCTAssertThrowsError(
            try DriverInstallFileSystem.inspect(
                path: target.path,
                requireRootOwnership: false
            )
        )
    }

    func testRejectsRelativeAndTraversalPaths() {
        XCTAssertThrowsError(
            try DriverInstallFileSystem.inspect(
                path: "usr/local/filter",
                requireRootOwnership: false
            )
        )

        XCTAssertThrowsError(
            try DriverInstallFileSystem.inspect(
                path: "/usr/local/../filter",
                requireRootOwnership: false
            )
        )
    }
}

// MARK: - Driver install file system
