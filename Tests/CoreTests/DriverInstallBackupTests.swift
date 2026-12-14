import XCTest
import Foundation
import CryptoKit

final class DriverInstallBackupTests: XCTestCase {

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)

        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true
        )

        let path = url.path
        if path.hasPrefix("/var/") {
            return URL(fileURLWithPath: "/private" + path)
        }
        return url
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func testCreateBackupAndVerifyContents() throws {
        let directory = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }

        let source = directory.appendingPathComponent("source.bin")
        let content = Data("HP Laser 102w backup test".utf8)
        try content.write(to: source)

        let expectedHash = sha256(content)

        let result = try DriverInstallBackup.create(
            sourcePath: source.path,
            expectedSHA256: expectedHash,
            requireRootOwnership: false
        )

        XCTAssertEqual(result.sha256, expectedHash)
        XCTAssertEqual(result.size, Int64(content.count))

        let backup = URL(fileURLWithPath: result.backupPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(try Data(contentsOf: backup), content)
    }

    func testHashMismatchDoesNotLeaveBackup() throws {
        let directory = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }

        let source = directory.appendingPathComponent("source.bin")
        let content = Data("original content".utf8)
        try content.write(to: source)

        XCTAssertThrowsError(
            try DriverInstallBackup.create(
                sourcePath: source.path,
                expectedSHA256: String(repeating: "0", count: 64),
                requireRootOwnership: false
            )
        )

        let remainingFiles = try FileManager.default.contentsOfDirectory(
            atPath: directory.path
        )

        XCTAssertEqual(remainingFiles, ["source.bin"])
    }
}
