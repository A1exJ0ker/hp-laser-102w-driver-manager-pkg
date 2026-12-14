import XCTest

extension CUPSQueueConfiguratorTests {
    func testFilterOwnershipFollowsVerifiedRollbackAndAllowsRetry() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let target = DriverResourceIntegrity.expectedFilterInstallPath
        let hash = DriverResourceIntegrity.expectedFilterSHA256
        let original = InstallTargetFileIdentity(targetPath: target, sha256: hash, size: 42, device: 1, inode: 2)
        let restored = DriverInstallAtomicResult(targetPath: target, sha256: hash, size: 42, device: 1, inode: 3)
        let unrelated = DriverInstallAtomicResult(targetPath: target, sha256: hash, size: 42, device: 1, inode: 4)
        let recorded = DriverInstallAtomicResult(targetPath: target, sha256: hash, size: 42, device: 1, inode: 2)

        let unrelatedData = try JSONEncoder().encode(unrelated)
        try unrelatedData.write(to: url)
        XCTAssertFalse(try ManagedQueueRecord.updateFilterOwnershipRecord(at: url, from: original, to: restored))
        XCTAssertEqual(try Data(contentsOf: url), unrelatedData)

        try JSONEncoder().encode(recorded).write(to: url)
        for _ in 0..<2 {
            XCTAssertTrue(try ManagedQueueRecord.updateFilterOwnershipRecord(at: url, from: original, to: restored))
            XCTAssertEqual(try JSONDecoder().decode(DriverInstallAtomicResult.self, from: Data(contentsOf: url)), restored)
        }
    }

    func testDamagedPPDRequiresRecordedFileIdentityAndDefiniteFormatError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ppd")
        defer { try? FileManager.default.removeItem(at: url) }
        let damaged = Data("truncated PPD".utf8)
        try damaged.write(to: url)
        let metadata = DriverInstallFileMetadata(device: 1, inode: 2, owner: 0, group: 0,
                                                 mode: 0o644, size: Int64(damaged.count))
        let record = ManagedQueueRecord(printerUUID: UUID(), ppdDevice: 1, ppdInode: 2,
                                        ppdHash: "fixture", deviceURI: Self.deviceURI)
        for status: Int32 in [0, 2, 3, 4] {
            let original = record.damagedPPD(at: url, metadata: metadata) { path, arguments in
                XCTAssertEqual(path, CUPSQueueConfigurator.cupstestppdPath)
                XCTAssertEqual(arguments, ["-q", url.path])
                return CUPSCommandResult(exitCode: status, stdout: "", stderr: "")
            }
            XCTAssertEqual(original, status == 3 ? damaged : nil)
        }
        let replacement = DriverInstallFileMetadata(device: 1, inode: 3, owner: 0, group: 0,
                                                    mode: 0o644, size: Int64(damaged.count))
        XCTAssertNil(record.damagedPPD(at: url, metadata: replacement) { _, _ in
            XCTFail("An unrecognized PPD must not reach the validator")
            return CUPSCommandResult(exitCode: 3, stdout: "", stderr: "")
        })
    }

    func testLocalQueueIdentityRequiresTheNamedPrinterAndAQueueNumber() {
        let uuid = UUID()
        let attributes = """
            printer-id (integer) = 15
            printer-name (nameWithoutLanguage) = Fixture
            printer-uuid (uri) = urn:uuid:\(uuid)
            """
        let identity = CUPSQueueConfigurator.localQueueIdentity("Fixture") { path, arguments in
            XCTAssertEqual(path, "/usr/bin/ipptool")
            XCTAssertTrue(arguments.contains("ipp://%2Fvar%2Frun%2Fcupsd/printers/Fixture"))
            return CUPSCommandResult(exitCode: 0, stdout: attributes, stderr: "")
        }
        XCTAssertEqual(identity?.id, 15)
        XCTAssertEqual(identity?.uuid, uuid)
        XCTAssertNil(CUPSQueueConfigurator.localQueueIdentity("Other") { _, _ in
            CUPSCommandResult(exitCode: 0, stdout: attributes, stderr: "")
        })
        XCTAssertNil(CUPSQueueConfigurator.localQueueIdentity("Fixture") { _, _ in
            CUPSCommandResult(exitCode: 0, stdout: attributes.replacingOccurrences(of: " = 15", with: " = 0"), stderr: "")
        })
    }

    func testQueueRepairChangesOnlyTheConfirmedOperationAndVerifiesReadback() throws {
        let name = "Fixture"
        let uri = "ipp://fixture.local/ipp/print"
        for repair in QueueStateRepair.allCases {
            var repaired = false
            var writes = 0
            let command = repair == .enable
                ? CUPSQueueConfigurator.cupsenablePath : CUPSQueueConfigurator.cupsacceptPath
            try ManagedQueueRecord.repairQueueState(name, operation: repair, runner: { path, args in
                if path == CUPSQueueConfigurator.lpstatPath {
                    XCTAssertEqual(args.last, name)
                    let output: String
                    switch args.first {
                    case "-v":
                        output = "device for \(name): \(uri)"
                    case "-p":
                        XCTAssertEqual(repair, .enable)
                        output = repaired ? "printer Fixture enabled since today" : "printer Fixture disabled since today"
                    default:
                        XCTAssertEqual(args.first, "-a")
                        XCTAssertEqual(repair, .acceptJobs)
                        output = repaired
                            ? "Fixture正在接受请求，时间始于Thu Nov 26 10:12:58 2026"
                            : "Fixture未接受请求，时间始于Thu Nov 26 10:12:58 2026 -\n\tPaused"
                    }
                    return CUPSCommandResult(exitCode: 0, stdout: output, stderr: "")
                }
                XCTAssertEqual(path, command)
                XCTAssertEqual(args, [name])
                writes += 1
                repaired = true
                return CUPSCommandResult(exitCode: 0, stdout: "", stderr: "")
            }, ownership: { actualName, actualURI in
                XCTAssertEqual(actualName, name)
                XCTAssertEqual(actualURI, uri)
                return CUPSQueueOwnership.appManaged.rawValue
            })
            XCTAssertEqual(writes, 1)
        }
    }

    func testQueueRepairRejectsAnUnmanagedDestination() {
        XCTAssertThrowsError(try ManagedQueueRecord.repairQueueState(
            "Fixture", operation: .enable, runner: { path, args in
                XCTAssertEqual(path, CUPSQueueConfigurator.lpstatPath)
                XCTAssertEqual(args, ["-v", "Fixture"])
                return CUPSCommandResult(exitCode: 0, stdout: "device for Fixture: ipp://fixture.local/ipp/print", stderr: "")
            }, ownership: { _, _ in CUPSQueueOwnership.unmanaged.rawValue }
        ))
    }
}
import Foundation

/// 全部使用 mock runner：本测试文件不会启动任何真实 CUPS 命令。
final class CUPSQueueConfiguratorTests: XCTestCase {
    func testManagedQueueRemovalVerifiesAbsenceBeforeRemovingRecord() throws {
        let name = Self.queueName
        let record = ManagedQueueRecord(
            printerUUID: UUID(), ppdDevice: 1, ppdInode: 2,
            ppdHash: "fixture", deviceURI: Self.deviceURI
        )
        let runner = MockCUPSRunner(responses: [
            .existingQueue(name), .deviceURI(name, Self.deviceURI),
            .result(0, "", ""), .result(0, "", ""), .missingQueue(name)
        ])
        var removedRecord: String?
        try ManagedQueueRecord.removeManagedQueue(
            name, runner: runner.asRunner(), loadRecord: { _ in record },
            verifyPPD: { _, _ in true }, removeRecord: { removedRecord = $0 }
        )
        XCTAssertEqual(removedRecord, name)
        XCTAssertEqual(runner.calls.map(\.arguments), [["-p", name], ["-v", name], ["-h", "/var/run/cupsd", "-o", name], ["-x", name], ["-p", name]])
    }

    func testManagedQueueRemovalPreservesRecordWhenDeletionIsUnconfirmed() {
        let name = Self.queueName
        let record = ManagedQueueRecord(
            printerUUID: UUID(), ppdDevice: 1, ppdInode: 2,
            ppdHash: "fixture", deviceURI: Self.deviceURI
        )
        let runner = MockCUPSRunner(responses: [
            .existingQueue(name), .deviceURI(name, Self.deviceURI),
            .result(0, "", ""), .failure, .existingQueue(name)
        ])
        XCTAssertThrowsError(try ManagedQueueRecord.removeManagedQueue(
            name, runner: runner.asRunner(), loadRecord: { _ in record },
            verifyPPD: { _, _ in true }, removeRecord: { _ in XCTFail("Record must remain") }
        ))
    }

    func testManagedQueueRemovalStopsForActiveJobsOrFailedJobQuery() {
        let name = Self.queueName
        let record = ManagedQueueRecord(
            printerUUID: nil, ppdDevice: 1, ppdInode: 2,
            ppdHash: "fixture", deviceURI: Self.deviceURI
        )
        for (exitCode, output) in [(Int32(0), "printer-1"), (Int32(1), "")] {
            let runner = MockCUPSRunner(responses: [
                .existingQueue(name), .deviceURI(name, Self.deviceURI),
                .result(exitCode, output, "")
            ])
            XCTAssertThrowsError(try ManagedQueueRecord.removeManagedQueue(
                name, runner: runner.asRunner(), loadRecord: { _ in record },
                verifyPPD: { _, _ in true }, removeRecord: { _ in XCTFail("Record must remain") }
            )) { error in
                switch (exitCode, error) {
                case (0, CUPSQueueConfiguratorError.queueHasActiveJobs),
                     (1, CUPSQueueConfiguratorError.queueJobsUnconfirmed): break
                default: XCTFail("Unexpected error: \(error)")
                }
            }
            XCTAssertFalse(runner.calls.contains { $0.arguments.first == "-x" })
        }
    }

    func testManagedAddressChangePersistsIntentAndReconcilesRetry() throws {
        let uuid = UUID()
        let name = Self.queueName
        let oldURI = Self.deviceURI
        let newURI = "ipp://new-printer.local:631/ipp/print"
        let change = QueueAddressChange(queueName: name, oldURI: oldURI, newURI: newURI, printerUUID: uuid)
        var record = ManagedQueueRecord(printerUUID: uuid, ppdDevice: 1, ppdInode: 2,
                                        ppdHash: "fixture", deviceURI: oldURI)
        var currentURI = oldURI
        var writes = 0
        let runner: CUPSCommandRunner = { path, arguments in
            if path == CUPSQueueConfigurator.lpadminPath {
                XCTAssertEqual(arguments, ["-p", name, "-v", newURI])
                XCTAssertEqual(record.pendingURI, newURI)
                currentURI = newURI
                writes += 1
                return CUPSCommandResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CUPSCommandResult(exitCode: 0, stdout: "device for \(name): \(currentURI)", stderr: "")
        }
        for _ in 0..<2 {
            try ManagedQueueRecord.updateAddress(
                change, confirmedUUID: uuid, runner: runner,
                loadRecord: { _ in record }, saveRecord: { record = $0; XCTAssertEqual($1, name) },
                verifyPPD: { _, _ in true }
            )
        }
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(record.deviceURI, newURI)
        XCTAssertNil(record.pendingURI)
    }

    func testAddressChangeRejectsUnmanagedQueueAndMismatchedIdentity() {
        let uuid = UUID()
        let change = QueueAddressChange(
            queueName: Self.queueName, oldURI: Self.deviceURI,
            newURI: "ipp://new-printer.local:631/ipp/print", printerUUID: uuid
        )
        let record = ManagedQueueRecord(printerUUID: uuid, ppdDevice: 1, ppdInode: 2,
                                        ppdHash: "fixture", deviceURI: Self.deviceURI)
        let runner = MockCUPSRunner()
        for (storedRecord, confirmedUUID) in [(nil, uuid), (record, UUID())] {
            XCTAssertThrowsError(try ManagedQueueRecord.updateAddress(
                change, confirmedUUID: confirmedUUID, runner: runner.asRunner(),
                loadRecord: { _ in storedRecord }, saveRecord: { _, _ in XCTFail("Unexpected write") },
                verifyPPD: { _, _ in true }
            ))
        }
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testInstalledPPDRejectsChangedFilterOrDefaultPaper() {
        let ppd = """
        *ModelName: "Test Printer"
        *cupsFilter: "application/vnd.cups-raster 0 /test/filter"
        *DefaultPageSize: Letter
        *DefaultResolution: 300dpi
        *DefaultColorModel: Gray
        """
        XCTAssertTrue(CUPSQueueConfigurator.installedPPDMatches(ppd, expected: ppd))
        XCTAssertFalse(CUPSQueueConfigurator.installedPPDMatches(
            ppd.replacingOccurrences(of: "/test/filter", with: "/other/filter"),
            expected: ppd
        ))
        XCTAssertFalse(CUPSQueueConfigurator.installedPPDMatches(
            ppd.replacingOccurrences(of: "Letter", with: "A4"), expected: ppd
        ))
    }

    private static let mockRoot = URL(
        fileURLWithPath: "/mock/HP-Laser-102w-DriverRoot",
        isDirectory: true
    ).standardizedFileURL

    private static let queueName = "HP_Laser_102w_Test"
    private static let deviceURI = "ipp://printer.local:631/ipp/print"
    private static let displayName = "HP Laser 102w"

    private static var trustedPPDPath: String {
        mockRoot.appendingPathComponent(
            DriverResourceIntegrity.expectedPPDPath
        ).standardizedFileURL.path
    }

    // MARK: - Normal creation

    func testCreateQueueUsesExactAbsoluteCommandsAndReturnsConfirmedIdentity() throws {
        let runner = MockCUPSRunner(responses: [
            .missingQueue(Self.queueName),
            .result(0, "", ""),
            .existingQueue(Self.queueName),
            .deviceURI(Self.queueName, Self.deviceURI)
        ])
        let parameters = try makeParameters()

        let identity = try CUPSQueueConfigurator.createQueue(
            parameters,
            runner: runner.asRunner()
        )

        XCTAssertEqual(
            identity,
            CreatedQueueIdentity(
                queueName: Self.queueName,
                deviceURI: Self.deviceURI
            )
        )
        XCTAssertEqual(runner.calls, [
            MockCUPSRunner.Call(
                launchPath: CUPSQueueConfigurator.lpstatPath,
                arguments: ["-p", Self.queueName]
            ),
            MockCUPSRunner.Call(
                launchPath: CUPSQueueConfigurator.lpadminPath,
                arguments: [
                    "-p", Self.queueName,
                    "-v", Self.deviceURI,
                    "-P", Self.trustedPPDPath,
                    "-D", Self.displayName,
                    "-E"
                ]
            ),
            MockCUPSRunner.Call(
                launchPath: CUPSQueueConfigurator.lpstatPath,
                arguments: ["-p", Self.queueName]
            ),
            MockCUPSRunner.Call(
                launchPath: CUPSQueueConfigurator.lpstatPath,
                arguments: ["-v", Self.queueName]
            )
        ])
        XCTAssertFalse(runner.calls.contains { call in
            call.arguments.first == "-x"
        })
    }

    // MARK: - Failure scoped to this queue only

    func testFailedCreateCommandNeverDeletesAnyQueue() throws {
        let runner = MockCUPSRunner(responses: [
            .missingQueue(Self.queueName),
            .result(1, "", "lpadmin: unable to create queue")
        ])
        let parameters = try makeParameters()

        XCTAssertThrowsError(
            try CUPSQueueConfigurator.createQueue(parameters, runner: runner.asRunner())
        ) { error in
            XCTAssertEqual(
                error as? CUPSQueueConfiguratorError,
                .creationFailed
            )
        }

        XCTAssertEqual(runner.calls.map(\.arguments), [
            ["-p", Self.queueName],
            [
                "-p", Self.queueName,
                "-v", Self.deviceURI,
                "-P", Self.trustedPPDPath,
                "-D", Self.displayName,
                "-E"
            ]
        ])
        XCTAssertFalse(runner.calls.contains { $0.arguments.first == "-x" })
    }

    func testUnconfirmedDeviceURINeverBecomesIdentityOrTriggersDelete() throws {
        let foreignURI = "ipp://other-printer.local:631/ipp/print"
        let runner = MockCUPSRunner(responses: [
            .missingQueue(Self.queueName),
            .result(0, "", ""),
            .existingQueue(Self.queueName),
            .deviceURI(Self.queueName, foreignURI)
        ])
        let parameters = try makeParameters()

        XCTAssertThrowsError(
            try CUPSQueueConfigurator.createQueue(parameters, runner: runner.asRunner())
        ) { error in
            XCTAssertEqual(
                error as? CUPSQueueConfiguratorError,
                .creationUnconfirmed
            )
        }

        XCTAssertFalse(runner.calls.contains { $0.arguments.first == "-x" })
    }

    func testRollbackDeletesConfirmedIdentityExactlyOnce() {
        let identity = CreatedQueueIdentity(
            queueName: Self.queueName,
            deviceURI: Self.deviceURI
        )
        let runner = MockCUPSRunner(responses: [
            .existingQueue(Self.queueName),
            .deviceURI(Self.queueName, Self.deviceURI),
            .result(0, "", "")
        ])

        XCTAssertNoThrow(
            try CUPSQueueConfigurator.rollback(identity: identity, runner: runner.asRunner())
        )

        XCTAssertEqual(runner.calls, [
            MockCUPSRunner.Call(
                launchPath: CUPSQueueConfigurator.lpstatPath,
                arguments: ["-p", Self.queueName]
            ),
            MockCUPSRunner.Call(
                launchPath: CUPSQueueConfigurator.lpstatPath,
                arguments: ["-v", Self.queueName]
            ),
            MockCUPSRunner.Call(
                launchPath: CUPSQueueConfigurator.lpadminPath,
                arguments: ["-x", Self.queueName]
            )
        ])
    }

    func testRollbackStopsWithoutDeletingWhenIdentityDoesNotMatch() {
        let identity = CreatedQueueIdentity(
            queueName: Self.queueName,
            deviceURI: Self.deviceURI
        )
        let runner = MockCUPSRunner(responses: [
            .existingQueue(Self.queueName),
            .deviceURI(
                Self.queueName,
                "ipp://other-printer.local:631/ipp/print"
            )
        ])

        XCTAssertThrowsError(
            try CUPSQueueConfigurator.rollback(identity: identity, runner: runner.asRunner())
        ) { error in
            XCTAssertEqual(
                error as? CUPSQueueConfiguratorError,
                .rollbackTargetMismatch
            )
        }
        XCTAssertFalse(runner.calls.contains { $0.arguments.first == "-x" })
    }

    func testRollbackStopsWithoutDeletingWhenQueueIsMissing() {
        let identity = CreatedQueueIdentity(
            queueName: Self.queueName,
            deviceURI: Self.deviceURI
        )
        let runner = MockCUPSRunner(responses: [
            .missingQueue(Self.queueName)
        ])

        XCTAssertThrowsError(
            try CUPSQueueConfigurator.rollback(identity: identity, runner: runner.asRunner())
        ) { error in
            XCTAssertEqual(
                error as? CUPSQueueConfiguratorError,
                .rollbackTargetMissing
            )
        }
        XCTAssertFalse(runner.calls.contains { $0.arguments.first == "-x" })
    }

    // MARK: - Preserve existing and unrelated queues

    func testExistingQueueIsPreservedWithoutCreateOrDelete() throws {
        let runner = MockCUPSRunner(responses: [
            .existingQueue(Self.queueName)
        ])
        let parameters = try makeParameters()

        XCTAssertThrowsError(
            try CUPSQueueConfigurator.createQueue(parameters, runner: runner.asRunner())
        ) { error in
            XCTAssertEqual(
                error as? CUPSQueueConfiguratorError,
                .queueAlreadyExists(Self.queueName)
            )
        }

        XCTAssertEqual(runner.calls.map(\.launchPath), [
            CUPSQueueConfigurator.lpstatPath
        ])
        XCTAssertEqual(runner.calls.map(\.arguments), [
            ["-p", Self.queueName]
        ])
    }

    func testUnclearQueuePresenceRefusesCreation() throws {
        let runner = MockCUPSRunner(responses: [
            .result(2, "", "lpstat: scheduler is not running")
        ])
        let parameters = try makeParameters()

        XCTAssertThrowsError(
            try CUPSQueueConfigurator.createQueue(parameters, runner: runner.asRunner())
        ) { error in
            XCTAssertEqual(
                error as? CUPSQueueConfiguratorError,
                .queuePresenceUnclear(Self.queueName)
            )
        }
        XCTAssertEqual(runner.calls.count, 1)
    }

    func testNoCommandEverTargetsAnUnrelatedQueue() throws {
        let unrelatedName = "Someones_Personal_Printer"
        let parameters = try makeParameters()
        let successRunner = MockCUPSRunner(responses: [
            .missingQueue(Self.queueName),
            .result(0, "", ""),
            .existingQueue(Self.queueName),
            .deviceURI(Self.queueName, Self.deviceURI)
        ])
        _ = try CUPSQueueConfigurator.createQueue(
            parameters,
            runner: successRunner.asRunner()
        )

        let identity = CreatedQueueIdentity(
            queueName: Self.queueName,
            deviceURI: Self.deviceURI
        )
        let rollbackRunner = MockCUPSRunner(responses: [
            .existingQueue(Self.queueName),
            .deviceURI(Self.queueName, Self.deviceURI),
            .result(0, "", "")
        ])
        try CUPSQueueConfigurator.rollback(
            identity: identity,
            runner: rollbackRunner.asRunner()
        )

        for call in successRunner.calls + rollbackRunner.calls {
            if call.arguments.first == "-x" || call.arguments.first == "-p" {
                XCTAssertEqual(call.arguments[1], Self.queueName)
                XCTAssertNotEqual(call.arguments[1], unrelatedName)
            }
        }
    }

    // MARK: - Validation table

    func testRejectsInvalidQueueNamesWithoutRunningCommands() {
        assertValidationRejected(
            queueName: "Bad Name",
            expected: .invalidQueueName
        )
        assertValidationRejected(
            queueName: "-LeadingHyphen",
            expected: .invalidQueueName
        )
        assertValidationRejected(
            queueName: String(repeating: "A", count: 128),
            expected: .invalidQueueName
        )
        assertValidationRejected(
            queueName: "queue/with/slash",
            expected: .invalidQueueName
        )
    }

    func testRejectsInvalidDeviceURIsWithoutRunningCommands() {
        assertValidationRejected(
            deviceURI: "http://printer.local:631/ipp/print",
            expected: .invalidDeviceURI
        )
        assertValidationRejected(
            deviceURI: "ipp:///ipp/print",
            expected: .invalidDeviceURI
        )
        assertValidationRejected(
            deviceURI: "ipp://user:secret@printer.local:631/ipp/print",
            expected: .invalidDeviceURI
        )
        assertValidationRejected(
            deviceURI: "ipp://printer.local:70000/ipp/print",
            expected: .invalidDeviceURI
        )
    }

    func testRejectsArbitraryAppPPDPathWithoutRunningCommands() {
        assertValidationRejected(
            ppdPath: "/tmp/anything/HP-Laser-102w.ppd",
            expected: .invalidPPD
        )
    }

    func testRejectsInvalidDisplayNamesWithoutRunningCommands() {
        assertValidationRejected(
            displayName: "",
            expected: .invalidDisplayName
        )
        assertValidationRejected(
            displayName: "HP\nLaser 102w",
            expected: .invalidDisplayName
        )
        assertValidationRejected(
            displayName: String(repeating: "x", count: 121),
            expected: .invalidDisplayName
        )
    }

    func testRejectsUntrustedPPDContentWithoutRunningCommands() {
        assertValidationRejected(
            hash: String(repeating: "0", count: 64),
            expected: .ppdHashMismatch
        )
        assertValidationRejected(
            fileExists: false,
            expected: .invalidPPD
        )
    }

    func testCLIDerivedPathIgnoresPlanSuppliedPathAndHash() throws {
        let configuration = InstallQueueConfiguration(
            queueName: Self.queueName,
            deviceURI: Self.deviceURI,
            displayName: Self.displayName,
            ppdSourcePath: "/tmp/arbitrary-app-supplied.ppd",
            ppdSHA256: String(repeating: "f", count: 64),
            cupsFilterPath: "/tmp/arbitrary-filter"
        )

        let parameters = try CUPSQueueConfigurator.validate(
            configuration: configuration,
            resourceRootProvider: { Self.mockRoot },
            fileValidator: { _ in true },
            hashProvider: { _ in DriverResourceIntegrity.expectedPPDSHA256 }
        )

        XCTAssertEqual(parameters.ppdPath, Self.trustedPPDPath)
        XCTAssertEqual(parameters.queueName, Self.queueName)
        XCTAssertEqual(parameters.deviceURI, Self.deviceURI)
    }

    func testProductionRunnerRejectsShellLaunchPathWithoutLaunchingProcess() {
        let runner = CUPSQueueConfigurator.processRunner()

        XCTAssertThrowsError(
            try runner("/bin/sh", ["-c", "echo should-not-run"])
        ) { error in
            XCTAssertEqual(
                error as? CUPSQueueConfiguratorError,
                .runnerRejectedPath("/bin/sh")
            )
        }
    }

    // MARK: - Fixtures

    private func makeParameters(
        queueName: String = CUPSQueueConfiguratorTests.queueName,
        deviceURI: String = CUPSQueueConfiguratorTests.deviceURI,
        ppdPath: String? = nil,
        displayName: String = CUPSQueueConfiguratorTests.displayName,
        hash: String? = DriverResourceIntegrity.expectedPPDSHA256,
        fileExists: Bool = true
    ) throws -> ValidatedQueueParameters {
        try CUPSQueueConfigurator.validate(
            queueName: queueName,
            deviceURI: deviceURI,
            ppdPath: ppdPath ?? Self.trustedPPDPath,
            displayName: displayName,
            resourceRootProvider: { Self.mockRoot },
            fileValidator: { _ in fileExists },
            hashProvider: { _ in hash }
        )
    }

    private func assertValidationRejected(
        queueName: String = CUPSQueueConfiguratorTests.queueName,
        deviceURI: String = CUPSQueueConfiguratorTests.deviceURI,
        ppdPath: String? = nil,
        displayName: String = CUPSQueueConfiguratorTests.displayName,
        hash: String? = DriverResourceIntegrity.expectedPPDSHA256,
        fileExists: Bool = true,
        expected: CUPSQueueConfiguratorError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let runner = MockCUPSRunner()

        do {
            let parameters = try CUPSQueueConfigurator.validate(
                queueName: queueName,
                deviceURI: deviceURI,
                ppdPath: ppdPath ?? Self.trustedPPDPath,
                displayName: displayName,
                resourceRootProvider: { Self.mockRoot },
                fileValidator: { _ in fileExists },
                hashProvider: { _ in hash }
            )
            _ = try CUPSQueueConfigurator.createQueue(
                parameters,
                runner: runner.asRunner()
            )
            XCTFail("预期校验失败", file: file, line: line)
        } catch let error as CUPSQueueConfiguratorError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("错误类型不正确：\(error)", file: file, line: line)
        }

        XCTAssertEqual(runner.calls.count, 0, "校验失败时不得执行任何命令", file: file, line: line)
    }
}

// MARK: - Mock runner

private final class MockCUPSRunner {
    struct Call: Equatable {
        let launchPath: String
        let arguments: [String]
    }

    enum Response {
        case result(Int32, String, String)
        case failure
    }

    enum MockError: Error {
        case injected
    }

    private var responses: [Response]
    private let fallback: Response
    private(set) var calls: [Call] = []

    init(
        responses: [Response] = [],
        fallback: Response = .result(0, "", "")
    ) {
        self.responses = responses
        self.fallback = fallback
    }

    func asRunner() -> CUPSCommandRunner {
        { launchPath, arguments in
            self.calls.append(
                Call(launchPath: launchPath, arguments: arguments)
            )

            let response = self.responses.isEmpty
                ? self.fallback
                : self.responses.removeFirst()

            switch response {
            case .result(let exitCode, let stdout, let stderr):
                return CUPSCommandResult(
                    exitCode: exitCode,
                    stdout: stdout,
                    stderr: stderr
                )
            case .failure:
                throw MockError.injected
            }
        }
    }
}

private extension MockCUPSRunner.Response {
    static func missingQueue(_ name: String) -> Self {
        .result(1, "", "lpstat: Invalid destination name: \(name)")
    }

    static func existingQueue(_ name: String) -> Self {
        .result(0, "printer \(name) is idle", "")
    }

    static func deviceURI(_ name: String, _ uri: String) -> Self {
        .result(0, "device for \(name): \(uri)", "")
    }
}
