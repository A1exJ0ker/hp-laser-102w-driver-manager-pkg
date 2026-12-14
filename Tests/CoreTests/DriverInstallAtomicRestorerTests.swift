import XCTest
import Foundation
import CryptoKit

final class DriverInstallAtomicRestorerTests: XCTestCase {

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

    private func state(_ url: URL) throws -> DriverInstallTargetState {
        try DriverInstallFileSystem.inspect(
            path: url.path,
            requireRootOwnership: false
        )
    }

    private enum InterruptRestore: Error {
        case afterTemporaryReady
    }

    private func makeInterruptedRestore() throws -> (
        directory: URL,
        target: URL,
        temporary: URL,
        backupPath: String,
        backupHash: String,
        installed: DriverInstallAtomicResult,
        prepared: DriverInstallRestoreResult,
        original: Data
    ) {
        let directory = try makeDirectory()
        let target = directory.appendingPathComponent("target.bin")
        let source = directory.appendingPathComponent("source.bin")
        let original = Data("original driver bytes".utf8)
        let replacement = Data("replacement driver bytes".utf8)

        do {
            try original.write(to: target)
            try replacement.write(to: source)

            let backup = try DriverInstallBackup.create(
                sourcePath: target.path,
                expectedSHA256: hash(original),
                requireRootOwnership: false
            )

            let installed = try DriverInstallAtomicInstaller.install(
                sourcePath: source.path,
                targetPath: target.path,
                expectedSHA256: hash(replacement),
                expectedExistingSHA256: hash(original),
                expectedTargetState: try state(target),
                requireRootOwnership: false
            )

            let temporaryName = ".target.bin.restore.\(UUID().uuidString)"
            let temporary = directory.appendingPathComponent(temporaryName)
            var prepared: DriverInstallRestoreResult?

            do {
                _ = try DriverInstallAtomicInstaller.restoreExisting(
                    backupPath: backup.backupPath,
                    expectedBackupSHA256: backup.sha256,
                    installed: installed,
                    requireRootOwnership: false,
                    temporaryName: temporaryName,
                    onTemporaryReady: { result in
                        prepared = result
                        // 模拟 Helper 在临时文件登记完成后立即中断。
                        throw InterruptRestore.afterTemporaryReady
                    }
                )
                throw NSError(
                    domain: "DriverInstallAtomicRestorerTests",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "预期恢复回调中断"]
                )
            } catch InterruptRestore.afterTemporaryReady {
                // 预期：恢复临时文件被保留，尚未执行交换。
            }

            guard let prepared else {
                throw NSError(
                    domain: "DriverInstallAtomicRestorerTests",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "没有取得恢复临时文件身份"]
                )
            }

            return (
                directory,
                target,
                temporary,
                backup.backupPath,
                backup.sha256,
                installed,
                prepared,
                original
            )
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func testRestoreOriginalFileFromVerifiedBackup() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let target = directory.appendingPathComponent("target.bin")
        let source = directory.appendingPathComponent("source.bin")
        let original = Data("original driver bytes".utf8)
        let replacement = Data("replacement driver bytes".utf8)

        try original.write(to: target)
        try replacement.write(to: source)

        let backup = try DriverInstallBackup.create(
            sourcePath: target.path,
            expectedSHA256: hash(original),
            requireRootOwnership: false
        )

        let originalState = try state(target)
        let installed = try DriverInstallAtomicInstaller.install(
            sourcePath: source.path,
            targetPath: target.path,
            expectedSHA256: hash(replacement),
            expectedExistingSHA256: hash(original),
            expectedTargetState: originalState,
            requireRootOwnership: false
        )

        let restored = try DriverInstallAtomicInstaller.restoreExisting(
            backupPath: backup.backupPath,
            expectedBackupSHA256: backup.sha256,
            installed: installed,
            requireRootOwnership: false
        )

        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(restored.sha256, hash(original))
        XCTAssertEqual(restored.size, Int64(original.count))
        XCTAssertNotEqual(restored.inode, installed.inode)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.backupPath))
    }

    func testRestoreRejectsExternallyModifiedInstalledTarget() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let target = directory.appendingPathComponent("target.bin")
        let source = directory.appendingPathComponent("source.bin")
        let original = Data("original driver bytes".utf8)
        let replacement = Data("replacement driver bytes".utf8)
        let external = Data("external replacement".utf8)

        try original.write(to: target)
        try replacement.write(to: source)

        let backup = try DriverInstallBackup.create(
            sourcePath: target.path,
            expectedSHA256: hash(original),
            requireRootOwnership: false
        )

        let installed = try DriverInstallAtomicInstaller.install(
            sourcePath: source.path,
            targetPath: target.path,
            expectedSHA256: hash(replacement),
            expectedExistingSHA256: hash(original),
            expectedTargetState: try state(target),
            requireRootOwnership: false
        )

        try external.write(to: target)

        XCTAssertThrowsError(
            try DriverInstallAtomicInstaller.restoreExisting(
                backupPath: backup.backupPath,
                expectedBackupSHA256: backup.sha256,
                installed: installed,
                requireRootOwnership: false
            )
        )

        XCTAssertEqual(try Data(contentsOf: target), external)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.backupPath))
    }

    func testRestoreUsesPredeclaredTemporaryName() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let target = directory.appendingPathComponent("target.bin")
        let source = directory.appendingPathComponent("source.bin")
        let original = Data("original driver bytes".utf8)
        let replacement = Data("replacement driver bytes".utf8)

        try original.write(to: target)
        try replacement.write(to: source)

        let backup = try DriverInstallBackup.create(
            sourcePath: target.path,
            expectedSHA256: hash(original),
            requireRootOwnership: false
        )

        let installed = try DriverInstallAtomicInstaller.install(
            sourcePath: source.path,
            targetPath: target.path,
            expectedSHA256: hash(replacement),
            expectedExistingSHA256: hash(original),
            expectedTargetState: try state(target),
            requireRootOwnership: false
        )

        let temporaryName =
            ".target.bin.restore.\(UUID().uuidString)"
        let temporaryPath = directory.appendingPathComponent(temporaryName)

        let restored = try DriverInstallAtomicInstaller.restoreExisting(
            backupPath: backup.backupPath,
            expectedBackupSHA256: backup.sha256,
            installed: installed,
            requireRootOwnership: false,
            temporaryName: temporaryName
        )

        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(restored.sha256, hash(original))
        XCTAssertEqual(restored.size, Int64(original.count))
        XCTAssertNotEqual(restored.inode, installed.inode)

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: temporaryPath.path),
            "恢复完成后，预登记临时文件应已清理"
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.backupPath))
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: backup.backupPath)),
            original
        )
    }

    func testResumeTemporaryReadyWhenSwapHasNotOccurred() throws {
        let context = try makeInterruptedRestore()
        defer { try? FileManager.default.removeItem(at: context.directory) }

        XCTAssertEqual(try Data(contentsOf: context.target),
                       Data("replacement driver bytes".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: context.temporary.path))

        try DriverInstallAtomicInstaller.resumeRestoreFromBackup(
            targetPath: context.target.path,
            temporaryPath: context.temporary.path,
            backupPath: context.backupPath,
            installed: context.installed,
            expectedBackupSHA256: context.backupHash,
            expectedBackupSize: Int64(context.original.count),
            restoredSHA256: context.prepared.sha256,
            restoredSize: context.prepared.size,
            restoredDevice: context.prepared.device,
            restoredInode: context.prepared.inode,
            stage: .temporaryReady,
            requireRootOwnership: false
        )

        XCTAssertEqual(try Data(contentsOf: context.target), context.original)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: context.temporary.path),
            "交换完成后，临时路径应暂时保存被换出的新安装文件"
        )
    }

    func testResumeTemporaryReadyWhenSwapAlreadyOccurred() throws {
        let context = try makeInterruptedRestore()
        defer { try? FileManager.default.removeItem(at: context.directory) }

        let arguments = (
            targetPath: context.target.path,
            temporaryPath: context.temporary.path,
            backupPath: context.backupPath,
            installed: context.installed,
            expectedBackupSHA256: context.backupHash,
            expectedBackupSize: Int64(context.original.count),
            restoredSHA256: context.prepared.sha256,
            restoredSize: context.prepared.size,
            restoredDevice: context.prepared.device,
            restoredInode: context.prepared.inode
        )

        // 第一次调用模拟交换已经发生、Journal 尚未推进的崩溃窗口。
        try DriverInstallAtomicInstaller.resumeRestoreFromBackup(
            targetPath: arguments.targetPath,
            temporaryPath: arguments.temporaryPath,
            backupPath: arguments.backupPath,
            installed: arguments.installed,
            expectedBackupSHA256: arguments.expectedBackupSHA256,
            expectedBackupSize: arguments.expectedBackupSize,
            restoredSHA256: arguments.restoredSHA256,
            restoredSize: arguments.restoredSize,
            restoredDevice: arguments.restoredDevice,
            restoredInode: arguments.restoredInode,
            stage: .temporaryReady,
            requireRootOwnership: false
        )

        // 第二次仍以 temporaryReady 接管，应识别为交换已发生，而不是再次交换。
        try DriverInstallAtomicInstaller.resumeRestoreFromBackup(
            targetPath: arguments.targetPath,
            temporaryPath: arguments.temporaryPath,
            backupPath: arguments.backupPath,
            installed: arguments.installed,
            expectedBackupSHA256: arguments.expectedBackupSHA256,
            expectedBackupSize: arguments.expectedBackupSize,
            restoredSHA256: arguments.restoredSHA256,
            restoredSize: arguments.restoredSize,
            restoredDevice: arguments.restoredDevice,
            restoredInode: arguments.restoredInode,
            stage: .temporaryReady,
            requireRootOwnership: false
        )

        XCTAssertEqual(try Data(contentsOf: context.target), context.original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: context.temporary.path))
    }

    func testResumeTargetMutatedCleanupIsReentrant() throws {
        let context = try makeInterruptedRestore()
        defer { try? FileManager.default.removeItem(at: context.directory) }

        let arguments = (
            targetPath: context.target.path,
            temporaryPath: context.temporary.path,
            backupPath: context.backupPath,
            installed: context.installed,
            expectedBackupSHA256: context.backupHash,
            expectedBackupSize: Int64(context.original.count),
            restoredSHA256: context.prepared.sha256,
            restoredSize: context.prepared.size,
            restoredDevice: context.prepared.device,
            restoredInode: context.prepared.inode
        )

        try DriverInstallAtomicInstaller.resumeRestoreFromBackup(
            targetPath: arguments.targetPath,
            temporaryPath: arguments.temporaryPath,
            backupPath: arguments.backupPath,
            installed: arguments.installed,
            expectedBackupSHA256: arguments.expectedBackupSHA256,
            expectedBackupSize: arguments.expectedBackupSize,
            restoredSHA256: arguments.restoredSHA256,
            restoredSize: arguments.restoredSize,
            restoredDevice: arguments.restoredDevice,
            restoredInode: arguments.restoredInode,
            stage: .temporaryReady,
            requireRootOwnership: false
        )

        // 第一次 targetMutated：删除被换出的旧安装文件。
        try DriverInstallAtomicInstaller.resumeRestoreFromBackup(
            targetPath: arguments.targetPath,
            temporaryPath: arguments.temporaryPath,
            backupPath: arguments.backupPath,
            installed: arguments.installed,
            expectedBackupSHA256: arguments.expectedBackupSHA256,
            expectedBackupSize: arguments.expectedBackupSize,
            restoredSHA256: arguments.restoredSHA256,
            restoredSize: arguments.restoredSize,
            restoredDevice: arguments.restoredDevice,
            restoredInode: arguments.restoredInode,
            stage: .targetMutated,
            requireRootOwnership: false
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: context.temporary.path))

        // 再次进入 targetMutated：允许临时文件已清理的崩溃重入状态。
        try DriverInstallAtomicInstaller.resumeRestoreFromBackup(
            targetPath: arguments.targetPath,
            temporaryPath: arguments.temporaryPath,
            backupPath: arguments.backupPath,
            installed: arguments.installed,
            expectedBackupSHA256: arguments.expectedBackupSHA256,
            expectedBackupSize: arguments.expectedBackupSize,
            restoredSHA256: arguments.restoredSHA256,
            restoredSize: arguments.restoredSize,
            restoredDevice: arguments.restoredDevice,
            restoredInode: arguments.restoredInode,
            stage: .targetMutated,
            requireRootOwnership: false
        )

        XCTAssertEqual(try Data(contentsOf: context.target), context.original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: context.temporary.path))
    }


    func testRestoreRejectsInvalidPredeclaredTemporaryNames() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let target = directory.appendingPathComponent("target.bin")
        let source = directory.appendingPathComponent("source.bin")
        let original = Data("original driver bytes".utf8)
        let replacement = Data("replacement driver bytes".utf8)

        try original.write(to: target)
        try replacement.write(to: source)

        let backup = try DriverInstallBackup.create(
            sourcePath: target.path,
            expectedSHA256: hash(original),
            requireRootOwnership: false
        )

        let installed = try DriverInstallAtomicInstaller.install(
            sourcePath: source.path,
            targetPath: target.path,
            expectedSHA256: hash(replacement),
            expectedExistingSHA256: hash(original),
            expectedTargetState: try state(target),
            requireRootOwnership: false
        )

        let invalidNames = [
            ".other.bin.restore.\(UUID().uuidString)",
            ".target.bin.restore.not-a-uuid"
        ]

        for invalidName in invalidNames {
            do {
                _ = try DriverInstallAtomicInstaller.restoreExisting(
                    backupPath: backup.backupPath,
                    expectedBackupSHA256: backup.sha256,
                    installed: installed,
                    requireRootOwnership: false,
                    temporaryName: invalidName
                )
                XCTFail("非法预登记名称应被拒绝：\(invalidName)")
            } catch let error as DriverInstallAtomicInstallerError {
                if case .invalidPath = error {
                    // Expected.
                } else {
                    XCTFail("预期 .invalidPath，实际错误：\(error)")
                }
            } catch {
                XCTFail("收到非预期错误类型：\(error)")
            }

            XCTAssertEqual(
                try Data(contentsOf: target),
                replacement,
                "拒绝非法名称时，不应修改已安装目标"
            )
            XCTAssertEqual(
                try Data(contentsOf: URL(fileURLWithPath: backup.backupPath)),
                original,
                "拒绝非法名称时，不应修改备份"
            )
        }
    }

}
