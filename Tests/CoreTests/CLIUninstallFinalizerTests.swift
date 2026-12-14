import XCTest
import Foundation

final class CLIUninstallFinalizerTests: XCTestCase {

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testRemoveVerifiedCLIRejectsUnexpectedPathEvenWithMatchingHash() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("hp102wctl")
        try Data("fixture".utf8).write(to: file)
        let hash = try XCTUnwrap(DriverResourceIntegrity.sha256(of: file))

        XCTAssertThrowsError(
            try CLIUninstallFinalizer.removeVerifiedCLI(
                atPath: file.path,
                expectedSHA256: hash,
                expectedPath: directory.appendingPathComponent("other").path
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testRemoveVerifiedCLIRemovesOnlyMatchingFile() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("hp102wctl")
        try Data("fixture".utf8).write(to: file)
        let hash = try XCTUnwrap(DriverResourceIntegrity.sha256(of: file))

        try CLIUninstallFinalizer.removeVerifiedCLI(
            atPath: file.path,
            expectedSHA256: hash,
            expectedPath: file.path
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testRemoveVerifiedCLIPreservesHashMismatch() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("hp102wctl")
        try Data("fixture".utf8).write(to: file)

        XCTAssertThrowsError(
            try CLIUninstallFinalizer.removeVerifiedCLI(
                atPath: file.path,
                expectedSHA256: String(repeating: "0", count: 64),
                expectedPath: file.path
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testRemoveEmptyInstallRootRemovesOnlyEmptyDirectory() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        try CLIUninstallFinalizer.removeEmptyInstallRoot(at: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testRemoveEmptyInstallRootRejectsNonEmptyDirectory() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let child = directory.appendingPathComponent("kept")
        try Data("fixture".utf8).write(to: child)

        XCTAssertThrowsError(try CLIUninstallFinalizer.removeEmptyInstallRoot(at: directory))
        XCTAssertTrue(FileManager.default.fileExists(atPath: child.path))
    }

    func testCleanupScriptQuotesPathsAndChecksParentBeforeRemoval() {
        let script = CLIUninstallFinalizer.cleanupScript(
            cliPath: "/tmp/path with space/hp102wctl",
            expectedSHA256: "abc123",
            installRoot: "/tmp/root",
            binPath: "/tmp/path with space",
            parentPID: 4242
        )

        XCTAssertTrue(script.contains("kill -0 4242"))
        XCTAssertTrue(script.contains("'/tmp/path with space/hp102wctl'"))
        XCTAssertTrue(script.contains("'abc123'"))
        XCTAssertTrue(script.contains("/bin/rmdir '/tmp/root'"))
        XCTAssertTrue(script.contains("mktemp /tmp/hp102w-finalizer-hash.XXXXXX"))
        XCTAssertTrue(script.contains("trap '/bin/rm -f \"$TMP_HASH\"' EXIT"))
        XCTAssertFalse(script.contains("hp102w-finalizer-hash.4242"))
        XCTAssertFalse(script.contains("hash.$$"))
    }
}
