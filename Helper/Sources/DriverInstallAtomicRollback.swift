import Foundation
import Darwin
import CryptoKit

enum DriverInstallAtomicRollbackError: Error {
    case invalidPath
    case openDirectoryFailed(Int32)
    case directoryNotTrusted
    case targetChanged
    case quarantineFailed(Int32)
    case restoreFailed(Int32)
    case synchronizeFailed(Int32)
    case removalCommittedButNotDurable(String, Int32)
    case recoveryArtifactPreserved(String, Int32)
}

enum DriverInstallAtomicRollback {

    private static let directoryFlags =
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    /// 撤销原目标为 missing 时创建的安装文件。
    /// 成功后目标不存在；备份/隔离文件不会被误当作普通临时文件清理。
    static func removeInstalledFile(
        _ installed: DriverInstallAtomicResult,
        requireRootOwnership: Bool,
        quarantineName predeclaredQuarantineName: String? = nil
    ) throws {
        let path = installed.targetPath

        guard path.hasPrefix("/"),
              !path.hasSuffix("/"),
              !path.contains("//") else {
            throw DriverInstallAtomicRollbackError.invalidPath
        }

        let components = path.split(separator: "/").map(String.init)
        guard components.count >= 2,
              components.allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }) else {
            throw DriverInstallAtomicRollbackError.invalidPath
        }

        let targetName = components.last!
        var directoryFD = Darwin.open("/", directoryFlags)

        guard directoryFD >= 0 else {
            throw DriverInstallAtomicRollbackError.openDirectoryFailed(errno)
        }
        defer { Darwin.close(directoryFD) }

        for component in components.dropLast() {
            let nextFD = component.withCString {
                Darwin.openat(directoryFD, $0, directoryFlags)
            }
            guard nextFD >= 0 else {
                throw DriverInstallAtomicRollbackError.openDirectoryFailed(errno)
            }

            var info = stat()
            guard Darwin.fstat(nextFD, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(nextFD)
                throw DriverInstallAtomicRollbackError.directoryNotTrusted
            }

            if requireRootOwnership {
                guard info.st_uid == 0,
                      (info.st_mode & 0o022) == 0 else {
                    Darwin.close(nextFD)
                    throw DriverInstallAtomicRollbackError.directoryNotTrusted
                }
            }

            Darwin.close(directoryFD)
            directoryFD = nextFD
        }

        try verifyTarget(
            directoryFD: directoryFD,
            targetName: targetName,
            installed: installed
        )

        // 原子移入同目录唯一隔离名，避免 check-then-unlink 竞态。
        let quarantineName = predeclaredQuarantineName
            ?? ".\(targetName).rollback.\(UUID().uuidString)"

        let quarantinePrefix = ".\(targetName).rollback."
        guard quarantineName.hasPrefix(quarantinePrefix),
              !quarantineName.contains("/"),
              UUID(uuidString: String(quarantineName.dropFirst(quarantinePrefix.count))) != nil else {
            throw DriverInstallAtomicRollbackError.invalidPath
        }

        let renameResult = targetName.withCString { target in
            quarantineName.withCString { quarantine in
                Darwin.renameatx_np(
                    directoryFD, target,
                    directoryFD, quarantine,
                    UInt32(RENAME_EXCL)
                )
            }
        }

        guard renameResult == 0 else {
            throw DriverInstallAtomicRollbackError.quarantineFailed(errno)
        }

        // 从隔离名重新核验 inode 和内容，不能仅依赖改名前的检查。
        let matches: Bool
        do {
            var info = stat()
            let statResult = quarantineName.withCString {
                Darwin.fstatat(
                    directoryFD, $0, &info, AT_SYMLINK_NOFOLLOW
                )
            }

            let hash = try hashFile(
                directoryFD: directoryFD,
                name: quarantineName
            )

            matches =
                statResult == 0 &&
                (info.st_mode & S_IFMT) == S_IFREG &&
                UInt64(info.st_dev) == installed.device &&
                UInt64(info.st_ino) == installed.inode &&
                hash == installed.sha256
        } catch {
            try restoreQuarantine(
                directoryFD: directoryFD,
                quarantineName: quarantineName,
                targetName: targetName
            )
            throw error
        }

        guard matches else {
            try restoreQuarantine(
                directoryFD: directoryFD,
                quarantineName: quarantineName,
                targetName: targetName
            )
            throw DriverInstallAtomicRollbackError.targetChanged
        }

        // 先持久化隔离改名，再移除已验证的本次安装文件。
        guard Darwin.fsync(directoryFD) == 0 else {
            let code = errno
            do {
                try restoreQuarantine(
                    directoryFD: directoryFD,
                    quarantineName: quarantineName,
                    targetName: targetName
                )
            } catch {
                throw DriverInstallAtomicRollbackError
                    .recoveryArtifactPreserved(quarantineName, code)
            }
            throw DriverInstallAtomicRollbackError.synchronizeFailed(code)
        }

        let unlinkResult = quarantineName.withCString {
            Darwin.unlinkat(directoryFD, $0, 0)
        }

        guard unlinkResult == 0 else {
            throw DriverInstallAtomicRollbackError
                .removalCommittedButNotDurable(quarantineName, errno)
        }

        guard Darwin.fsync(directoryFD) == 0 else {
            throw DriverInstallAtomicRollbackError
                .removalCommittedButNotDurable(quarantineName, errno)
        }
    }


    /// 清理已经原子隔离的安装文件。
    /// 只允许删除与 Journal 中完整身份一致的文件。
    /// allowAlreadyAbsent 仅用于恢复意图已持久化后的幂等重入。
    static func cleanupQuarantine(
        _ installed: DriverInstallAtomicResult,
        quarantinePath: String,
        requireRootOwnership: Bool,
        allowAlreadyAbsent: Bool,
        verifyOnly: Bool = false
    ) throws {
        let targetPath = installed.targetPath

        guard targetPath.hasPrefix("/"),
              !targetPath.hasSuffix("/"),
              !targetPath.contains("//"),
              quarantinePath.hasPrefix("/"),
              !quarantinePath.contains("//") else {
            throw DriverInstallAtomicRollbackError.invalidPath
        }

        let components = targetPath.split(separator: "/").map(String.init)
        guard components.count >= 2,
              components.allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }) else {
            throw DriverInstallAtomicRollbackError.invalidPath
        }

        let targetName = components.last!
        let parentPath = URL(fileURLWithPath: targetPath)
            .deletingLastPathComponent().path
        let quarantineURL = URL(fileURLWithPath: quarantinePath)
        let quarantineName = quarantineURL.lastPathComponent
        let prefix = ".\(targetName).rollback."

        guard quarantineURL.deletingLastPathComponent().path == parentPath,
              quarantineName.hasPrefix(prefix),
              !quarantineName.contains("/"),
              let quarantineID = UUID(
                  uuidString: String(quarantineName.dropFirst(prefix.count))
              ),
              quarantineID.uuidString == String(
                  quarantineName.dropFirst(prefix.count)
              ).uppercased() else {
            throw DriverInstallAtomicRollbackError.invalidPath
        }

        var directoryFD = Darwin.open("/", directoryFlags)
        guard directoryFD >= 0 else {
            throw DriverInstallAtomicRollbackError.openDirectoryFailed(errno)
        }
        defer { Darwin.close(directoryFD) }

        for component in components.dropLast() {
            let nextFD = component.withCString {
                Darwin.openat(directoryFD, $0, directoryFlags)
            }
            guard nextFD >= 0 else {
                throw DriverInstallAtomicRollbackError.openDirectoryFailed(errno)
            }

            var info = stat()
            guard Darwin.fstat(nextFD, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(nextFD)
                throw DriverInstallAtomicRollbackError.directoryNotTrusted
            }

            if requireRootOwnership {
                guard info.st_uid == 0,
                      (info.st_mode & 0o022) == 0 else {
                    Darwin.close(nextFD)
                    throw DriverInstallAtomicRollbackError.directoryNotTrusted
                }
            }

            Darwin.close(directoryFD)
            directoryFD = nextFD
        }

        // 隔离文件存在期间，原目标必须保持不存在。
        var targetInfo = stat()
        let targetResult = targetName.withCString {
            Darwin.fstatat(
                directoryFD, $0, &targetInfo, AT_SYMLINK_NOFOLLOW
            )
        }
        guard targetResult != 0, errno == ENOENT else {
            throw DriverInstallAtomicRollbackError.targetChanged
        }

        var quarantineInfo = stat()
        let quarantineResult = quarantineName.withCString {
            Darwin.fstatat(
                directoryFD, $0, &quarantineInfo, AT_SYMLINK_NOFOLLOW
            )
        }

        if quarantineResult != 0 {
            if errno == ENOENT && allowAlreadyAbsent {
                return
            }
            throw DriverInstallAtomicRollbackError.targetChanged
        }

        guard (quarantineInfo.st_mode & S_IFMT) == S_IFREG,
              UInt64(quarantineInfo.st_dev) == installed.device,
              UInt64(quarantineInfo.st_ino) == installed.inode,
              quarantineInfo.st_size == installed.size else {
            throw DriverInstallAtomicRollbackError.targetChanged
        }

        let hash = try hashFile(
            directoryFD: directoryFD,
            name: quarantineName
        )
        guard hash == installed.sha256 else {
            throw DriverInstallAtomicRollbackError.targetChanged
        }

        // 再次检查路径身份，避免按文件名直接删除替换后的对象。
        var finalInfo = stat()
        let finalResult = quarantineName.withCString {
            Darwin.fstatat(
                directoryFD, $0, &finalInfo, AT_SYMLINK_NOFOLLOW
            )
        }
        guard finalResult == 0,
              (finalInfo.st_mode & S_IFMT) == S_IFREG,
              UInt64(finalInfo.st_dev) == installed.device,
              UInt64(finalInfo.st_ino) == installed.inode,
              finalInfo.st_size == installed.size else {
            throw DriverInstallAtomicRollbackError.targetChanged
        }

        // 验证模式只确认文件身份，不执行删除。
        // 调用方应先持久化 targetMutated 阶段，再执行实际清理。
        if verifyOnly {
            return
        }

        let unlinkResult = quarantineName.withCString {
            Darwin.unlinkat(directoryFD, $0, 0)
        }
        guard unlinkResult == 0 else {
            throw DriverInstallAtomicRollbackError
                .removalCommittedButNotDurable(quarantineName, errno)
        }

        guard Darwin.fsync(directoryFD) == 0 else {
            throw DriverInstallAtomicRollbackError
                .removalCommittedButNotDurable(quarantineName, errno)
        }
    }

    private static func restoreQuarantine(
        directoryFD: Int32,
        quarantineName: String,
        targetName: String
    ) throws {
        let result = quarantineName.withCString { quarantine in
            targetName.withCString { target in
                Darwin.renameatx_np(
                    directoryFD, quarantine,
                    directoryFD, target,
                    UInt32(RENAME_EXCL)
                )
            }
        }

        guard result == 0 else {
            throw DriverInstallAtomicRollbackError
                .recoveryArtifactPreserved(quarantineName, errno)
        }

        guard Darwin.fsync(directoryFD) == 0 else {
            throw DriverInstallAtomicRollbackError.synchronizeFailed(errno)
        }
    }

    private static func verifyTarget(
        directoryFD: Int32,
        targetName: String,
        installed: DriverInstallAtomicResult
    ) throws {
        var info = stat()
        let result = targetName.withCString {
            Darwin.fstatat(
                directoryFD, $0, &info, AT_SYMLINK_NOFOLLOW
            )
        }

        guard result == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              UInt64(info.st_dev) == installed.device,
              UInt64(info.st_ino) == installed.inode else {
            throw DriverInstallAtomicRollbackError.targetChanged
        }

        let hash = try hashFile(
            directoryFD: directoryFD,
            name: targetName
        )
        guard hash == installed.sha256 else {
            throw DriverInstallAtomicRollbackError.targetChanged
        }
    }

    private static func hashFile(
        directoryFD: Int32,
        name: String
    ) throws -> String {
        let fd = name.withCString {
            Darwin.openat(
                directoryFD, $0,
                O_RDONLY | O_NOFOLLOW | O_CLOEXEC
            )
        }
        guard fd >= 0 else {
            throw DriverInstallAtomicRollbackError.targetChanged
        }
        defer { Darwin.close(fd) }

        var before = stat()
        guard Darwin.fstat(fd, &before) == 0,
              (before.st_mode & S_IFMT) == S_IFREG else {
            throw DriverInstallAtomicRollbackError.targetChanged
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        while true {
            let count = buffer.withUnsafeMutableBufferPointer {
                Darwin.read(fd, $0.baseAddress, $0.count)
            }
            guard count >= 0 else {
                throw DriverInstallAtomicRollbackError.targetChanged
            }
            if count == 0 { break }
            hasher.update(data: Data(buffer[0..<count]))
        }

        var after = stat()
        guard Darwin.fstat(fd, &after) == 0,
              before.st_dev == after.st_dev,
              before.st_ino == after.st_ino,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw DriverInstallAtomicRollbackError.targetChanged
        }

        var pathInfo = stat()
        let pathResult = name.withCString {
            Darwin.fstatat(
                directoryFD, $0, &pathInfo, AT_SYMLINK_NOFOLLOW
            )
        }
        guard pathResult == 0,
              pathInfo.st_dev == after.st_dev,
              pathInfo.st_ino == after.st_ino else {
            throw DriverInstallAtomicRollbackError.targetChanged
        }

        return hasher.finalize()
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
