import XCTest
import Foundation
import CryptoKit

final class DriverInstallAtomicInstallerTests: XCTestCase {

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

    private func inspect(_ url: URL) throws -> DriverInstallTargetState {
        try DriverInstallFileSystem.inspect(
            path: url.path,
            requireRootOwnership: false
        )
    }

    func testInstallWhenTargetIsMissing() throws {
        let directory = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }

        let source = directory.appendingPathComponent("source.bin")
        let target = directory.appendingPathComponent("target.bin")
        let content = Data("new filter content".utf8)

        try content.write(to: source)

        let result = try DriverInstallAtomicInstaller.install(
            sourcePath: source.path,
            targetPath: target.path,
            expectedSHA256: sha256(content),
            expectedExistingSHA256: nil,
            expectedTargetState: .missing,
            requireRootOwnership: false
        )

        XCTAssertEqual(result.sha256, sha256(content))
        XCTAssertEqual(result.size, Int64(content.count))
        XCTAssertEqual(try Data(contentsOf: target), content)

        guard case .existing(let installedState) = try inspect(target) else {
            XCTFail("Expected the installed target to exist")
            return
        }
        XCTAssertEqual(result.device, installedState.device)
        XCTAssertEqual(result.inode, installedState.inode)

        let files = try FileManager.default.contentsOfDirectory(
            atPath: directory.path
        )
        XCTAssertEqual(Set(files), Set(["source.bin", "target.bin"]))
    }

    func testFirstInstallPreparesMissingParentDirectoriesWithoutFollowingSymlinks() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("cups/filter", isDirectory: true)
        let target = directory.appendingPathComponent("rastertoqpdl")
        try DriverInstallAtomicInstaller.verifyTargetAbsent(at: target.path, requireRootOwnership: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        try DriverInstallAtomicInstaller.verifyTargetAbsent(
            at: target.path, prepareDirectories: true, requireRootOwnership: false
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        let symlink = root.appendingPathComponent("redirect")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: directory)
        XCTAssertThrowsError(try DriverInstallAtomicInstaller.verifyTargetAbsent(
            at: symlink.appendingPathComponent("rastertoqpdl").path,
            prepareDirectories: true, requireRootOwnership: false
        ))
    }

    func testAtomicallyReplaceExistingTarget() throws {
        let directory = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }

        let source = directory.appendingPathComponent("source.bin")
        let target = directory.appendingPathComponent("target.bin")

        let newContent = Data("new trusted filter".utf8)
        try newContent.write(to: source)
        try Data("old filter".utf8).write(to: target)

        let originalState = try inspect(target)
        guard case .existing = originalState else {
            XCTFail("Expected an existing target")
            return
        }

        let result = try DriverInstallAtomicInstaller.install(
            sourcePath: source.path,
            targetPath: target.path,
            expectedSHA256: sha256(newContent),
            expectedExistingSHA256: sha256(Data("old filter".utf8)),
            expectedTargetState: originalState,
            requireRootOwnership: false
        )

        XCTAssertEqual(result.sha256, sha256(newContent))
        XCTAssertEqual(try Data(contentsOf: target), newContent)

        guard case .existing(let installedState) = try inspect(target) else {
            XCTFail("Expected the replaced target to exist")
            return
        }
        XCTAssertEqual(result.device, installedState.device)
        XCTAssertEqual(result.inode, installedState.inode)

        let files = try FileManager.default.contentsOfDirectory(
            atPath: directory.path
        )
        XCTAssertEqual(Set(files), Set(["source.bin", "target.bin"]))
    }

    func testRejectChangedTargetAndPreserveItsContents() throws {
        let directory = try makeTemporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }

        let source = directory.appendingPathComponent("source.bin")
        let target = directory.appendingPathComponent("target.bin")

        let newContent = Data("new trusted filter".utf8)
        let originalContent = Data("old filter".utf8)
        // Same-size modification: metadata checks alone cannot detect it.
        let changedContent = Data("bad filter".utf8)

        try newContent.write(to: source)
        try originalContent.write(to: target)

        let originalState = try inspect(target)

        // Modify the target after capturing its expected identity and metadata.
        try changedContent.write(to: target)

        XCTAssertThrowsError(
            try DriverInstallAtomicInstaller.install(
                sourcePath: source.path,
                targetPath: target.path,
                expectedSHA256: sha256(newContent),
                expectedExistingSHA256: sha256(originalContent),
                expectedTargetState: originalState,
                requireRootOwnership: false
            )
        )

        XCTAssertEqual(try Data(contentsOf: target), changedContent)

        let files = try FileManager.default.contentsOfDirectory(
            atPath: directory.path
        )
        XCTAssertEqual(Set(files), Set(["source.bin", "target.bin"]))
    }
}
