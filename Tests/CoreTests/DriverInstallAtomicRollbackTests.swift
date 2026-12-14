import XCTest
import Foundation
import CryptoKit

final class DriverInstallAtomicRollbackTests: XCTestCase {

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true
        )
        if url.path.hasPrefix("/var/") {
            return URL(fileURLWithPath: "/private" + url.path)
        }
        return url
    }

    private func hash(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func testRemoveNewlyInstalledFile() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appendingPathComponent("source.bin")
        let target = directory.appendingPathComponent("target.bin")
        let content = Data("newly installed filter".utf8)
        try content.write(to: source)

        let installed = try DriverInstallAtomicInstaller.install(
            sourcePath: source.path,
            targetPath: target.path,
            expectedSHA256: hash(content),
            expectedExistingSHA256: nil,
            expectedTargetState: .missing,
            requireRootOwnership: false
        )

        try DriverInstallAtomicRollback.removeInstalledFile(
            installed,
            requireRootOwnership: false
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path),
            ["source.bin"]
        )
    }

    func testRollbackRejectsExternallyReplacedTarget() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appendingPathComponent("source.bin")
        let target = directory.appendingPathComponent("target.bin")
        let installedContent = Data("newly installed filter".utf8)
        let externalContent = Data("external replacement".utf8)
        try installedContent.write(to: source)

        let installed = try DriverInstallAtomicInstaller.install(
            sourcePath: source.path,
            targetPath: target.path,
            expectedSHA256: hash(installedContent),
            expectedExistingSHA256: nil,
            expectedTargetState: .missing,
            requireRootOwnership: false
        )

        try FileManager.default.removeItem(at: target)
        try externalContent.write(to: target)

        XCTAssertThrowsError(
            try DriverInstallAtomicRollback.removeInstalledFile(
                installed,
                requireRootOwnership: false
            )
        )

        XCTAssertEqual(try Data(contentsOf: target), externalContent)
    }

    func testCleanupQuarantineVerifyOnlyPreservesFileThenRemovesIt() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appendingPathComponent("source.bin")
        let target = directory.appendingPathComponent("target.bin")
        let content = Data("recovery quarantine content".utf8)
        try content.write(to: source)

        let installed = try DriverInstallAtomicInstaller.install(
            sourcePath: source.path,
            targetPath: target.path,
            expectedSHA256: hash(content),
            expectedExistingSHA256: nil,
            expectedTargetState: .missing,
            requireRootOwnership: false
        )

        let quarantine = directory.appendingPathComponent(
            ".target.bin.rollback.\(UUID().uuidString)"
        )
        try FileManager.default.moveItem(at: target, to: quarantine)

        try DriverInstallAtomicRollback.cleanupQuarantine(
            installed,
            quarantinePath: quarantine.path,
            requireRootOwnership: false,
            allowAlreadyAbsent: false,
            verifyOnly: true
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(try Data(contentsOf: quarantine), content)

        try DriverInstallAtomicRollback.cleanupQuarantine(
            installed,
            quarantinePath: quarantine.path,
            requireRootOwnership: false,
            allowAlreadyAbsent: false
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: quarantine.path))
    }

    func testCleanupQuarantineRejectsMissingFileUnlessAllowed() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appendingPathComponent("source.bin")
        let target = directory.appendingPathComponent("target.bin")
        let content = Data("missing quarantine content".utf8)
        try content.write(to: source)

        let installed = try DriverInstallAtomicInstaller.install(
            sourcePath: source.path,
            targetPath: target.path,
            expectedSHA256: hash(content),
            expectedExistingSHA256: nil,
            expectedTargetState: .missing,
            requireRootOwnership: false
        )

        let quarantine = directory.appendingPathComponent(
            ".target.bin.rollback.\(UUID().uuidString)"
        )
        try FileManager.default.moveItem(at: target, to: quarantine)
        try FileManager.default.removeItem(at: quarantine)

        XCTAssertThrowsError(
            try DriverInstallAtomicRollback.cleanupQuarantine(
                installed,
                quarantinePath: quarantine.path,
                requireRootOwnership: false,
                allowAlreadyAbsent: false
            )
        )

        XCTAssertNoThrow(
            try DriverInstallAtomicRollback.cleanupQuarantine(
                installed,
                quarantinePath: quarantine.path,
                requireRootOwnership: false,
                allowAlreadyAbsent: true
            )
        )
    }

}