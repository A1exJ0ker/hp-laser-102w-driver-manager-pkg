import Foundation
import Darwin
import CryptoKit

struct DriverInstallRestoreResult: Equatable {
    let targetPath: String
    let sha256: String
    let size: Int64
    let device: UInt64
    let inode: UInt64
}

enum DriverInstallAtomicInstallerError: Error {
    case invalidPath
    case invalidHash
    case invalidExistingHash
    case openDirectoryFailed(Int32)
    case directoryNotTrusted
    case openSourceFailed(Int32)
    case openTargetFailed(Int32)
    case targetNotRegular
    case targetNotTrusted
    case targetHashMismatch
    case targetChangedDuringVerification
    case sourceNotRegular
    case sourceHashMismatch
    case sourceChanged
    case createTemporaryFailed(Int32)
    case readFailed(Int32)
    case writeFailed(Int32)
    case metadataFailed(Int32)
    case synchronizeFailed(Int32)
    case targetStateChanged
    case atomicOperationFailed(Int32)
    case rollbackFailed(Int32)
    case cleanupFailed(Int32)
    case restoreCommittedButNotDurable(DriverInstallRestoreResult, Int32)

    // 原子替换已经完成；后续目录同步或旧文件清理失败。
    // associated result 用于识别本次安装产生的 inode。
    case committedButNotDurable(DriverInstallAtomicResult, Int32)
}

struct DriverInstallAtomicResult: Equatable, Codable {
    let targetPath: String
    let sha256: String
    let size: Int64
    let device: UInt64
    let inode: UInt64
}

enum DriverInstallAtomicInstaller {
    private static let directoryFlags =
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    // 执行前确认固定目标仍不存在。逐级打开父目录并拒绝符号链接。
    static func verifyTargetAbsent(
        at path: String = DriverResourceIntegrity.expectedFilterInstallPath,
        prepareDirectories: Bool = false,
        requireRootOwnership: Bool = true
    ) throws {
        guard path.hasPrefix("/"),
              !path.hasSuffix("/"),
              !path.contains("//") else {
            throw DriverInstallAtomicInstallerError.invalidPath
        }

        let components = path.split(separator: "/").map(String.init)
        guard components.count >= 2,
              components.allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }) else {
            throw DriverInstallAtomicInstallerError.invalidPath
        }

        var directoryFD = Darwin.open("/", directoryFlags)
        guard directoryFD >= 0 else {
            throw DriverInstallAtomicInstallerError.openDirectoryFailed(errno)
        }
        defer { Darwin.close(directoryFD) }

        for component in components.dropLast() {
            var nextFD = component.withCString {
                Darwin.openat(directoryFD, $0, directoryFlags)
            }
            if nextFD < 0, errno == ENOENT {
                if !prepareDirectories { return }
                let result = component.withCString { Darwin.mkdirat(directoryFD, $0, 0o755) }
                guard result == 0 || errno == EEXIST else {
                    throw DriverInstallAtomicInstallerError.openDirectoryFailed(errno)
                }
                nextFD = component.withCString {
                    Darwin.openat(directoryFD, $0, directoryFlags)
                }
            }
            guard nextFD >= 0 else {
                throw DriverInstallAtomicInstallerError.openDirectoryFailed(errno)
            }

            var info = stat()
            guard Darwin.fstat(nextFD, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  !requireRootOwnership || (info.st_uid == 0 && (info.st_mode & 0o022) == 0) else {
                Darwin.close(nextFD)
                throw DriverInstallAtomicInstallerError.directoryNotTrusted
            }

            Darwin.close(directoryFD)
            directoryFD = nextFD
        }

        var info = stat()
        let result = components.last!.withCString {
            Darwin.fstatat(
                directoryFD, $0, &info, AT_SYMLINK_NOFOLLOW
            )
        }

        if result == 0 {
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }
        guard errno == ENOENT else {
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }
    }

    // 执行时重新验证固定系统目标。整个读取过程使用目录 FD、
    // O_NOFOLLOW 和 inode/时间戳复核，不依赖预检查阶段的文件状态。
    static func verifyExistingTarget(
        expectedSHA256: String,
        requireRootOwnership: Bool
    ) throws -> DriverInstallFileMetadata {
        guard expectedSHA256.count == 64,
              expectedSHA256.allSatisfy({ $0.isHexDigit }) else {
            throw DriverInstallAtomicInstallerError.invalidHash
        }

        let path = DriverResourceIntegrity.expectedFilterInstallPath

        guard path.hasPrefix("/"),
              !path.hasSuffix("/"),
              !path.contains("//") else {
            throw DriverInstallAtomicInstallerError.invalidPath
        }

        let components = path.split(separator: "/").map(String.init)
        guard components.count >= 2,
              components.allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }) else {
            throw DriverInstallAtomicInstallerError.invalidPath
        }

        let targetName = components.last!
        let parentComponents = components.dropLast()

        var directoryFD = Darwin.open("/", directoryFlags)
        guard directoryFD >= 0 else {
            throw DriverInstallAtomicInstallerError.openDirectoryFailed(errno)
        }
        defer { Darwin.close(directoryFD) }

        for component in parentComponents {
            let nextFD = component.withCString {
                Darwin.openat(directoryFD, $0, directoryFlags)
            }

            guard nextFD >= 0 else {
                throw DriverInstallAtomicInstallerError.openDirectoryFailed(errno)
            }

            var directoryInfo = stat()
            guard Darwin.fstat(nextFD, &directoryInfo) == 0,
                  (directoryInfo.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(nextFD)
                throw DriverInstallAtomicInstallerError.directoryNotTrusted
            }

            if requireRootOwnership {
                guard directoryInfo.st_uid == 0,
                      (directoryInfo.st_mode & 0o022) == 0 else {
                    Darwin.close(nextFD)
                    throw DriverInstallAtomicInstallerError.directoryNotTrusted
                }
            }

            Darwin.close(directoryFD)
            directoryFD = nextFD
        }

        var pathInfo = stat()
        let statResult = targetName.withCString {
            Darwin.fstatat(
                directoryFD,
                $0,
                &pathInfo,
                AT_SYMLINK_NOFOLLOW
            )
        }

        guard statResult == 0 else {
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }

        guard (pathInfo.st_mode & S_IFMT) == S_IFREG else {
            throw DriverInstallAtomicInstallerError.targetNotRegular
        }

        let targetFD = targetName.withCString {
            Darwin.openat(
                directoryFD,
                $0,
                O_RDONLY | O_NOFOLLOW | O_CLOEXEC
            )
        }

        guard targetFD >= 0 else {
            throw DriverInstallAtomicInstallerError.openTargetFailed(errno)
        }
        defer { Darwin.close(targetFD) }

        var before = stat()
        guard Darwin.fstat(targetFD, &before) == 0,
              (before.st_mode & S_IFMT) == S_IFREG,
              before.st_dev == pathInfo.st_dev,
              before.st_ino == pathInfo.st_ino else {
            throw DriverInstallAtomicInstallerError.targetChangedDuringVerification
        }

        if requireRootOwnership {
            guard before.st_uid == 0,
                  (before.st_mode & 0o022) == 0 else {
                throw DriverInstallAtomicInstallerError.targetNotTrusted
            }
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        while true {
            let count = buffer.withUnsafeMutableBufferPointer {
                Darwin.read(targetFD, $0.baseAddress, $0.count)
            }

            if count < 0 {
                if errno == EINTR { continue }
                throw DriverInstallAtomicInstallerError.readFailed(errno)
            }
            if count == 0 { break }

            hasher.update(data: Data(buffer[0..<count]))
        }

        let actualHash = hasher.finalize()
            .map { String(format: "%02x", $0) }
            .joined()

        var after = stat()
        guard Darwin.fstat(targetFD, &after) == 0,
              before.st_dev == after.st_dev,
              before.st_ino == after.st_ino,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw DriverInstallAtomicInstallerError.targetChangedDuringVerification
        }

        var finalPathInfo = stat()
        let finalStatResult = targetName.withCString {
            Darwin.fstatat(
                directoryFD,
                $0,
                &finalPathInfo,
                AT_SYMLINK_NOFOLLOW
            )
        }

        guard finalStatResult == 0,
              finalPathInfo.st_dev == after.st_dev,
              finalPathInfo.st_ino == after.st_ino else {
            throw DriverInstallAtomicInstallerError.targetChangedDuringVerification
        }

        guard actualHash == expectedSHA256.lowercased() else {
            throw DriverInstallAtomicInstallerError.targetHashMismatch
        }

        return DriverInstallFileMetadata(
            device: UInt64(after.st_dev),
            inode: UInt64(after.st_ino),
            owner: UInt32(after.st_uid),
            group: UInt32(after.st_gid),
            mode: UInt16(after.st_mode & 0o7777),
            size: Int64(after.st_size)
        )
    }

    static func install(
        sourcePath: String,
        targetPath: String,
        expectedSHA256: String,
        expectedExistingSHA256: String?,
        expectedTargetState: DriverInstallTargetState,
        requireRootOwnership: Bool,
        temporaryName predeclaredTemporaryName: String? = nil,
        beforeCommit: ((DriverInstallFileMetadata) throws -> Void)? = nil
    ) throws -> DriverInstallAtomicResult {
        guard expectedSHA256.count == 64,
              expectedSHA256.allSatisfy({ $0.isHexDigit }) else {
            throw DriverInstallAtomicInstallerError.invalidHash
        }

        switch expectedTargetState {
        case .missing:
            guard expectedExistingSHA256 == nil else {
                throw DriverInstallAtomicInstallerError.invalidExistingHash
            }

        case .existing:
            guard let oldHash = expectedExistingSHA256,
                  oldHash.count == 64,
                  oldHash.allSatisfy({ $0.isHexDigit }) else {
                throw DriverInstallAtomicInstallerError.invalidExistingHash
            }
        }

        let sourceFD = sourcePath.withCString {
            Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }

        guard sourceFD >= 0 else {
            throw DriverInstallAtomicInstallerError.openSourceFailed(errno)
        }
        defer { Darwin.close(sourceFD) }

        var sourceBefore = stat()
        guard Darwin.fstat(sourceFD, &sourceBefore) == 0,
              (sourceBefore.st_mode & S_IFMT) == S_IFREG else {
            throw DriverInstallAtomicInstallerError.sourceNotRegular
        }

        let targetComponents = try validatedComponents(targetPath)
        let targetName = targetComponents.last!
        let parentComponents = targetComponents.dropLast()

        var directoryFD = Darwin.open("/", directoryFlags)
        guard directoryFD >= 0 else {
            throw DriverInstallAtomicInstallerError.openDirectoryFailed(errno)
        }
        defer { Darwin.close(directoryFD) }

        for component in parentComponents {
            let nextFD = component.withCString {
                Darwin.openat(directoryFD, $0, directoryFlags)
            }

            guard nextFD >= 0 else {
                throw DriverInstallAtomicInstallerError.openDirectoryFailed(errno)
            }

            var info = stat()
            guard Darwin.fstat(nextFD, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(nextFD)
                throw DriverInstallAtomicInstallerError.directoryNotTrusted
            }

            if requireRootOwnership {
                guard info.st_uid == 0,
                      (info.st_mode & 0o022) == 0 else {
                    Darwin.close(nextFD)
                    throw DriverInstallAtomicInstallerError.directoryNotTrusted
                }
            }

            Darwin.close(directoryFD)
            directoryFD = nextFD
        }

        // Verify the target still has the state recorded in the install plan.
        try verifyTargetState(
            directoryFD: directoryFD,
            targetName: targetName,
            expected: expectedTargetState
        )

        if case .existing = expectedTargetState {
            let actualOldHash = try hashFileAt(
                directoryFD: directoryFD,
                name: targetName
            )

            guard actualOldHash == expectedExistingSHA256!.lowercased() else {
                throw DriverInstallAtomicInstallerError.targetStateChanged
            }
        }

                let temporaryName = predeclaredTemporaryName

                    ?? ".\(targetName).install.\(UUID().uuidString)"


                if let predeclaredTemporaryName {

                    let installPrefix = ".\(targetName).install."

                    guard predeclaredTemporaryName.hasPrefix(installPrefix),

                          !predeclaredTemporaryName.contains("/"),

                          UUID(uuidString: String(

                              predeclaredTemporaryName.dropFirst(installPrefix.count)

                          )) != nil else {

                        throw DriverInstallAtomicInstallerError.invalidPath

                    }

                }
        let temporaryFD = temporaryName.withCString {
            Darwin.openat(
                directoryFD,
                $0,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                mode_t(0o600)
            )
        }

        guard temporaryFD >= 0 else {
            throw DriverInstallAtomicInstallerError.createTemporaryFailed(errno)
        }

        var keepTemporary = false
        defer {
            Darwin.close(temporaryFD)
            if !keepTemporary {
                temporaryName.withCString {
                    _ = Darwin.unlinkat(directoryFD, $0, 0)
                }
            }
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var copiedSize: Int64 = 0

        while true {
            let count = buffer.withUnsafeMutableBufferPointer {
                Darwin.read(sourceFD, $0.baseAddress, $0.count)
            }

            if count < 0 {
                throw DriverInstallAtomicInstallerError.readFailed(errno)
            }
            if count == 0 { break }

            hasher.update(data: Data(buffer[0..<count]))

            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBufferPointer {
                    Darwin.write(
                        temporaryFD,
                        $0.baseAddress!.advanced(by: offset),
                        count - offset
                    )
                }

                guard written > 0 else {
                    throw DriverInstallAtomicInstallerError.writeFailed(
                        written < 0 ? errno : EIO
                    )
                }
                offset += written
            }

            copiedSize += Int64(count)
        }

        let actualHash = hasher.finalize()
            .map { String(format: "%02x", $0) }
            .joined()

        guard actualHash == expectedSHA256.lowercased() else {
            throw DriverInstallAtomicInstallerError.sourceHashMismatch
        }

        var sourceAfter = stat()
        guard Darwin.fstat(sourceFD, &sourceAfter) == 0,
              sourceBefore.st_dev == sourceAfter.st_dev,
              sourceBefore.st_ino == sourceAfter.st_ino,
              sourceBefore.st_size == sourceAfter.st_size,
              sourceBefore.st_mtimespec.tv_sec == sourceAfter.st_mtimespec.tv_sec,
              sourceBefore.st_mtimespec.tv_nsec == sourceAfter.st_mtimespec.tv_nsec,
              copiedSize == Int64(sourceAfter.st_size) else {
            throw DriverInstallAtomicInstallerError.sourceChanged
        }

        if requireRootOwnership {
            guard Darwin.fchown(temporaryFD, 0, 0) == 0 else {
                throw DriverInstallAtomicInstallerError.metadataFailed(errno)
            }
        }

        guard Darwin.fchmod(
            temporaryFD,
            sourceBefore.st_mode & 0o7777
        ) == 0 else {
            throw DriverInstallAtomicInstallerError.metadataFailed(errno)
        }

        guard Darwin.fsync(temporaryFD) == 0 else {
            throw DriverInstallAtomicInstallerError.synchronizeFailed(errno)
        }

        // 完成写入、权限设置和 fsync 后，先持久化临时文件身份。
        // 登记失败时不执行原子提交。
        if let beforeCommit {
            var temporaryInfo = stat()
            guard Darwin.fstat(temporaryFD, &temporaryInfo) == 0,
                  (temporaryInfo.st_mode & S_IFMT) == S_IFREG,
                  Int64(temporaryInfo.st_size) == copiedSize else {
                throw DriverInstallAtomicInstallerError.targetStateChanged
            }

            let metadata = DriverInstallFileMetadata(
                device: UInt64(temporaryInfo.st_dev),
                inode: UInt64(temporaryInfo.st_ino),
                owner: UInt32(temporaryInfo.st_uid),
                group: UInt32(temporaryInfo.st_gid),
                mode: UInt16(temporaryInfo.st_mode & 0o7777),
                size: Int64(temporaryInfo.st_size)
            )

            try beforeCommit(metadata)
        }

        // Recheck target immediately before the atomic operation.
        try verifyTargetState(
            directoryFD: directoryFD,
            targetName: targetName,
            expected: expectedTargetState
        )

        let operationResult: Int32

        switch expectedTargetState {
        case .missing:
            operationResult = temporaryName.withCString { temporary in
                targetName.withCString { target in
                    Darwin.renameatx_np(
                        directoryFD, temporary,
                        directoryFD, target,
                        UInt32(RENAME_EXCL)
                    )
                }
            }

        case .existing(let expectedMetadata):
            let swapResult = temporaryName.withCString { temporary in
                targetName.withCString { target in
                    Darwin.renameatx_np(
                        directoryFD, temporary,
                        directoryFD, target,
                        UInt32(RENAME_SWAP)
                    )
                }
            }

            guard swapResult == 0 else {
                throw DriverInstallAtomicInstallerError.atomicOperationFailed(errno)
            }

            // After swap, the temporary name refers to the displaced old file.
            var displaced = stat()
            let displacedResult = temporaryName.withCString {
                Darwin.fstatat(
                    directoryFD,
                    $0,
                    &displaced,
                    AT_SYMLINK_NOFOLLOW
                )
            }

            let displacedHash = try? hashFileAt(
                directoryFD: directoryFD,
                name: temporaryName
            )

            let matches =
                displacedResult == 0 &&
                UInt64(displaced.st_dev) == expectedMetadata.device &&
                UInt64(displaced.st_ino) == expectedMetadata.inode &&
                (displaced.st_mode & S_IFMT) == S_IFREG &&
                displacedHash == expectedExistingSHA256?.lowercased()

            if !matches {
                let rollback = temporaryName.withCString { temporary in
                    targetName.withCString { target in
                        Darwin.renameatx_np(
                            directoryFD, temporary,
                            directoryFD, target,
                            UInt32(RENAME_SWAP)
                        )
                    }
                }

                if rollback != 0 {
                    throw DriverInstallAtomicInstallerError.rollbackFailed(errno)
                }

                throw DriverInstallAtomicInstallerError.targetStateChanged
            }

            operationResult = 0
        }

        guard operationResult == 0 else {
            throw DriverInstallAtomicInstallerError.atomicOperationFailed(errno)
        }

        // Capture the installed inode immediately after the atomic operation.
        // Do this before directory synchronization or cleanup can fail.
        var installedInfo = stat()
        guard Darwin.fstat(temporaryFD, &installedInfo) == 0,
              (installedInfo.st_mode & S_IFMT) == S_IFREG else {
            keepTemporary = true
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }

        var targetInfo = stat()
        let targetStatResult = targetName.withCString {
            Darwin.fstatat(
                directoryFD,
                $0,
                &targetInfo,
                AT_SYMLINK_NOFOLLOW
            )
        }

        guard targetStatResult == 0,
              (targetInfo.st_mode & S_IFMT) == S_IFREG,
              targetInfo.st_dev == installedInfo.st_dev,
              targetInfo.st_ino == installedInfo.st_ino else {
            keepTemporary = true
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }

        let installedResult = DriverInstallAtomicResult(
            targetPath: targetPath,
            sha256: actualHash,
            size: copiedSize,
            device: UInt64(installedInfo.st_dev),
            inode: UInt64(installedInfo.st_ino)
        )

        // Persist the replacement before removing the displaced old file.
        if case .existing = expectedTargetState {
            guard Darwin.fsync(directoryFD) == 0 else {
                let syncError = errno

                let rollback = temporaryName.withCString { temporary in
                    targetName.withCString { target in
                        Darwin.renameatx_np(
                            directoryFD, temporary,
                            directoryFD, target,
                            UInt32(RENAME_SWAP)
                        )
                    }
                }

                guard rollback == 0 else {
                    keepTemporary = true
                    throw DriverInstallAtomicInstallerError.rollbackFailed(errno)
                }

                guard Darwin.fsync(directoryFD) == 0 else {
                    keepTemporary = true
                    throw DriverInstallAtomicInstallerError.rollbackFailed(errno)
                }

                throw DriverInstallAtomicInstallerError.synchronizeFailed(syncError)
            }

            // The old inode remains available until the new target is durable.
            let unlinkResult = temporaryName.withCString {
                Darwin.unlinkat(directoryFD, $0, 0)
            }

            guard unlinkResult == 0 else {
                keepTemporary = true
                throw DriverInstallAtomicInstallerError
                    .committedButNotDurable(installedResult, errno)
            }

            guard Darwin.fsync(directoryFD) == 0 else {
                throw DriverInstallAtomicInstallerError
                    .committedButNotDurable(installedResult, errno)
            }
        } else {
            keepTemporary = true

            guard Darwin.fsync(directoryFD) == 0 else {
                throw DriverInstallAtomicInstallerError
                    .committedButNotDurable(installedResult, errno)
            }
        }

        return installedResult
    }

    private static func hashFileAt(
        directoryFD: Int32,
        name: String
    ) throws -> String {
        let fileFD = name.withCString {
            Darwin.openat(
                directoryFD,
                $0,
                O_RDONLY | O_NOFOLLOW | O_CLOEXEC
            )
        }

        guard fileFD >= 0 else {
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }
        defer { Darwin.close(fileFD) }

        var before = stat()
        guard Darwin.fstat(fileFD, &before) == 0,
              (before.st_mode & S_IFMT) == S_IFREG else {
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        while true {
            let count = buffer.withUnsafeMutableBufferPointer {
                Darwin.read(fileFD, $0.baseAddress, $0.count)
            }

            guard count >= 0 else {
                throw DriverInstallAtomicInstallerError.readFailed(errno)
            }

            if count == 0 { break }
            hasher.update(data: Data(buffer[0..<count]))
        }

        var after = stat()
        guard Darwin.fstat(fileFD, &after) == 0,
              before.st_dev == after.st_dev,
              before.st_ino == after.st_ino,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw DriverInstallAtomicInstallerError.sourceChanged
        }

        var pathInfo = stat()
        let pathResult = name.withCString {
            Darwin.fstatat(
                directoryFD,
                $0,
                &pathInfo,
                AT_SYMLINK_NOFOLLOW
            )
        }

        guard pathResult == 0,
              pathInfo.st_dev == after.st_dev,
              pathInfo.st_ino == after.st_ino else {
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }

        return hasher.finalize()
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func validatedComponents(_ path: String) throws -> [String] {
        guard path.hasPrefix("/"),
              !path.hasSuffix("/"),
              !path.contains("//") else {
            throw DriverInstallAtomicInstallerError.invalidPath
        }

        let components = path.split(separator: "/").map(String.init)

        guard components.count >= 2,
              components.allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }) else {
            throw DriverInstallAtomicInstallerError.invalidPath
        }

        return components
    }

    private static func verifyTargetState(
        directoryFD: Int32,
        targetName: String,
        expected: DriverInstallTargetState
    ) throws {
        var info = stat()
        let result = targetName.withCString {
            Darwin.fstatat(
                directoryFD,
                $0,
                &info,
                AT_SYMLINK_NOFOLLOW
            )
        }

        switch expected {
        case .missing:
            guard result != 0, errno == ENOENT else {
                throw DriverInstallAtomicInstallerError.targetStateChanged
            }

        case .existing(let metadata):
            guard result == 0,
                  (info.st_mode & S_IFMT) == S_IFREG,
                  UInt64(info.st_dev) == metadata.device,
                  UInt64(info.st_ino) == metadata.inode,
                  UInt32(info.st_uid) == metadata.owner,
                  UInt32(info.st_gid) == metadata.group,
                  UInt16(info.st_mode & 0o7777) == metadata.mode,
                  Int64(info.st_size) == metadata.size else {
                throw DriverInstallAtomicInstallerError.targetStateChanged
            }
        }
    }
}

// MARK: - Atomic restoration from a verified pre-install backup

extension DriverInstallAtomicInstaller {

    static func restoreExisting(
        backupPath: String,
        expectedBackupSHA256: String,
        installed: DriverInstallAtomicResult,
        requireRootOwnership: Bool,
        temporaryName predeclaredTemporaryName: String? = nil,
        onTemporaryReady: ((DriverInstallRestoreResult) throws -> Void)? = nil,
        onTargetMutated: (() throws -> Void)? = nil,
        onCleanupComplete: (() throws -> Void)? = nil
    ) throws -> DriverInstallRestoreResult {

        guard expectedBackupSHA256.count == 64,
              expectedBackupSHA256.allSatisfy({ $0.isHexDigit }) else {
            throw DriverInstallAtomicInstallerError.invalidHash
        }

        let targetComponents = try validatedComponents(installed.targetPath)
        let backupComponents = try validatedComponents(backupPath)

        let targetParent = "/" + targetComponents.dropLast().joined(separator: "/")
        let backupParent = "/" + backupComponents.dropLast().joined(separator: "/")

        // Backup must be a sibling of the exact target being restored.
        guard targetParent == backupParent else {
            throw DriverInstallAtomicInstallerError.invalidPath
        }

        let targetName = targetComponents.last!
        let backupName = backupComponents.last!

        var directoryFD = Darwin.open("/", directoryFlags)
        guard directoryFD >= 0 else {
            throw DriverInstallAtomicInstallerError.openDirectoryFailed(errno)
        }
        defer { Darwin.close(directoryFD) }

        for component in targetComponents.dropLast() {
            let nextFD = component.withCString {
                Darwin.openat(directoryFD, $0, directoryFlags)
            }
            guard nextFD >= 0 else {
                throw DriverInstallAtomicInstallerError.openDirectoryFailed(errno)
            }

            var info = stat()
            guard Darwin.fstat(nextFD, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(nextFD)
                throw DriverInstallAtomicInstallerError.directoryNotTrusted
            }

            if requireRootOwnership {
                guard info.st_uid == 0,
                      (info.st_mode & 0o022) == 0 else {
                    Darwin.close(nextFD)
                    throw DriverInstallAtomicInstallerError.directoryNotTrusted
                }
            }

            Darwin.close(directoryFD)
            directoryFD = nextFD
        }

        // The backup must be a regular file with the expected contents.
        let backupFD = backupName.withCString {
            Darwin.openat(
                directoryFD, $0,
                O_RDONLY | O_NOFOLLOW | O_CLOEXEC
            )
        }
        guard backupFD >= 0 else {
            throw DriverInstallAtomicInstallerError.openSourceFailed(errno)
        }
        defer { Darwin.close(backupFD) }

        var backupBefore = stat()
        guard Darwin.fstat(backupFD, &backupBefore) == 0,
              (backupBefore.st_mode & S_IFMT) == S_IFREG else {
            throw DriverInstallAtomicInstallerError.sourceNotRegular
        }

        let backupHash = try hashFileAt(
            directoryFD: directoryFD,
            name: backupName
        )
        guard backupHash == expectedBackupSHA256.lowercased() else {
            throw DriverInstallAtomicInstallerError.sourceHashMismatch
        }

        // Refuse to restore over a target that is no longer our installation.
        try verifyInstalledTarget(
            directoryFD: directoryFD,
            targetName: targetName,
            installed: installed
        )

        
        if let predeclaredTemporaryName {
            let restorePrefix = ".\(targetName).restore."
            guard predeclaredTemporaryName.hasPrefix(restorePrefix),
                  !predeclaredTemporaryName.contains("/"),
                  UUID(uuidString: String(predeclaredTemporaryName.dropFirst(restorePrefix.count))) != nil else {
                throw DriverInstallAtomicInstallerError.invalidPath
            }
        }
let temporaryName = predeclaredTemporaryName ?? ".\(targetName).restore.\(UUID().uuidString)"
        let temporaryFD = temporaryName.withCString {
            Darwin.openat(
                directoryFD, $0,
                O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                mode_t(0o600)
            )
        }
        guard temporaryFD >= 0 else {
            throw DriverInstallAtomicInstallerError.createTemporaryFailed(errno)
        }

        var keepTemporary = false
        defer {
            Darwin.close(temporaryFD)
            if !keepTemporary {
                temporaryName.withCString {
                    _ = Darwin.unlinkat(directoryFD, $0, 0)
                }
            }
        }

        // Copy and hash the backup into a new sibling inode.
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var copiedSize: Int64 = 0

        while true {
            let count = buffer.withUnsafeMutableBufferPointer {
                Darwin.read(backupFD, $0.baseAddress, $0.count)
            }
            guard count >= 0 else {
                throw DriverInstallAtomicInstallerError.readFailed(errno)
            }
            if count == 0 { break }

            hasher.update(data: Data(buffer[0..<count]))

            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBufferPointer {
                    Darwin.write(
                        temporaryFD,
                        $0.baseAddress!.advanced(by: offset),
                        count - offset
                    )
                }
                guard written > 0 else {
                    throw DriverInstallAtomicInstallerError.writeFailed(
                        written < 0 ? errno : EIO
                    )
                }
                offset += written
            }
            copiedSize += Int64(count)
        }

        let copiedHash = hasher.finalize()
            .map { String(format: "%02x", $0) }
            .joined()

        guard copiedHash == expectedBackupSHA256.lowercased(),
              copiedSize == Int64(backupBefore.st_size) else {
            throw DriverInstallAtomicInstallerError.sourceHashMismatch
        }

        var backupAfter = stat()
        guard Darwin.fstat(backupFD, &backupAfter) == 0,
              backupBefore.st_dev == backupAfter.st_dev,
              backupBefore.st_ino == backupAfter.st_ino,
              backupBefore.st_size == backupAfter.st_size,
              backupBefore.st_mtimespec.tv_sec == backupAfter.st_mtimespec.tv_sec,
              backupBefore.st_mtimespec.tv_nsec == backupAfter.st_mtimespec.tv_nsec,
              backupBefore.st_ctimespec.tv_sec == backupAfter.st_ctimespec.tv_sec,
              backupBefore.st_ctimespec.tv_nsec == backupAfter.st_ctimespec.tv_nsec else {
            throw DriverInstallAtomicInstallerError.sourceChanged
        }

        if requireRootOwnership {
            guard Darwin.fchown(temporaryFD, 0, 0) == 0 else {
                throw DriverInstallAtomicInstallerError.metadataFailed(errno)
            }
        }

        guard Darwin.fchmod(
            temporaryFD,
            backupBefore.st_mode & 0o7777
        ) == 0 else {
            throw DriverInstallAtomicInstallerError.metadataFailed(errno)
        }

        guard Darwin.fsync(temporaryFD) == 0 else {
            throw DriverInstallAtomicInstallerError.synchronizeFailed(errno)
        }

        // 在交换前读取恢复临时文件身份，并先持久化给调用方。
        var preparedInfo = stat()
        guard Darwin.fstat(temporaryFD, &preparedInfo) == 0,
              (preparedInfo.st_mode & S_IFMT) == S_IFREG,
              Int64(preparedInfo.st_size) == copiedSize else {
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }

        let preparedRestore = DriverInstallRestoreResult(
            targetPath: installed.targetPath,
            sha256: copiedHash,
            size: copiedSize,
            device: UInt64(preparedInfo.st_dev),
            inode: UInt64(preparedInfo.st_ino)
        )

        if let onTemporaryReady {
            // 回调失败时保留临时文件，避免 Journal 已部分登记而文件被删除。
            keepTemporary = true
            try onTemporaryReady(preparedRestore)
        }

        // Recheck immediately before swapping.
        try verifyInstalledTarget(
            directoryFD: directoryFD,
            targetName: targetName,
            installed: installed
        )

        let swapResult = temporaryName.withCString { temporary in
            targetName.withCString { target in
                Darwin.renameatx_np(
                    directoryFD, temporary,
                    directoryFD, target,
                    UInt32(RENAME_SWAP)
                )
            }
        }
        guard swapResult == 0 else {
            throw DriverInstallAtomicInstallerError.atomicOperationFailed(errno)
        }

        // The temporary name now refers to the displaced installation.
        var displaced = stat()
        let displacedResult = temporaryName.withCString {
            Darwin.fstatat(
                directoryFD, $0, &displaced, AT_SYMLINK_NOFOLLOW
            )
        }
        let displacedHash = try? hashFileAt(
            directoryFD: directoryFD,
            name: temporaryName
        )

        let displacedMatches =
            displacedResult == 0 &&
            (displaced.st_mode & S_IFMT) == S_IFREG &&
            UInt64(displaced.st_dev) == installed.device &&
            UInt64(displaced.st_ino) == installed.inode &&
            displacedHash == installed.sha256

        if !displacedMatches {
            let rollback = temporaryName.withCString { temporary in
                targetName.withCString { target in
                    Darwin.renameatx_np(
                        directoryFD, temporary,
                        directoryFD, target,
                        UInt32(RENAME_SWAP)
                    )
                }
            }
            if rollback != 0 {
                keepTemporary = true
                throw DriverInstallAtomicInstallerError.rollbackFailed(errno)
            }
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }

        var restoredInfo = stat()
        guard Darwin.fstat(temporaryFD, &restoredInfo) == 0,
              (restoredInfo.st_mode & S_IFMT) == S_IFREG,
              UInt64(restoredInfo.st_dev) == preparedRestore.device,
              UInt64(restoredInfo.st_ino) == preparedRestore.inode else {
            keepTemporary = true
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }

        let restored = preparedRestore

        // Persist the restored target before deleting the displaced installation.
        guard Darwin.fsync(directoryFD) == 0 else {
            let syncError = errno
            let rollback = temporaryName.withCString { temporary in
                targetName.withCString { target in
                    Darwin.renameatx_np(
                        directoryFD, temporary,
                        directoryFD, target,
                        UInt32(RENAME_SWAP)
                    )
                }
            }
            guard rollback == 0 else {
                keepTemporary = true
                throw DriverInstallAtomicInstallerError.rollbackFailed(errno)
            }
            guard Darwin.fsync(directoryFD) == 0 else {
                keepTemporary = true
                throw DriverInstallAtomicInstallerError.rollbackFailed(errno)
            }
            throw DriverInstallAtomicInstallerError.synchronizeFailed(syncError)
        }

        if let onTargetMutated {
            // 此时目标已恢复且目录变更已 fsync；回调失败必须保留被换出的文件。
            keepTemporary = true
            try onTargetMutated()
        }

        let unlinkResult = temporaryName.withCString {
            Darwin.unlinkat(directoryFD, $0, 0)
        }
        guard unlinkResult == 0 else {
            keepTemporary = true
            throw DriverInstallAtomicInstallerError
                .restoreCommittedButNotDurable(restored, errno)
        }

        guard Darwin.fsync(directoryFD) == 0 else {
            throw DriverInstallAtomicInstallerError
                .restoreCommittedButNotDurable(restored, errno)
        }

        try onCleanupComplete?()
        return restored
    }

    /// 按 Journal 中持久化的身份接管中断的备份恢复。
    /// 仅接受身份完全匹配的交换前、交换后或清理后状态。
    static func resumeRestoreFromBackup(
        targetPath: String,
        temporaryPath: String,
        backupPath: String,
        installed: DriverInstallAtomicResult,
        expectedBackupSHA256: String,
        expectedBackupSize: Int64,
        restoredSHA256: String,
        restoredSize: Int64,
        restoredDevice: UInt64,
        restoredInode: UInt64,
        stage: DriverInstallRecoveryStage,
        requireRootOwnership: Bool
    ) throws {
        let targetParts = try validatedComponents(targetPath)
        let temporaryParts = try validatedComponents(temporaryPath)
        let backupParts = try validatedComponents(backupPath)

        let parent = "/" + targetParts.dropLast().joined(separator: "/")
        let temporaryParent = "/" + temporaryParts.dropLast().joined(separator: "/")
        let backupParent = "/" + backupParts.dropLast().joined(separator: "/")
        let targetName = targetParts.last!
        let temporaryName = temporaryParts.last!
        let backupName = backupParts.last!
        let prefix = ".\(targetName).restore."

        guard targetPath == installed.targetPath,
              parent == temporaryParent,
              parent == backupParent,
              temporaryName.hasPrefix(prefix),
              UUID(uuidString: String(temporaryName.dropFirst(prefix.count))) != nil,
              expectedBackupSHA256.count == 64,
              expectedBackupSHA256.allSatisfy({ $0.isHexDigit }),
              restoredSHA256.count == 64,
              restoredSHA256.allSatisfy({ $0.isHexDigit }),
              restoredSize >= 0,
              stage == .intentRecorded || restoredInode > 0 else {
            throw DriverInstallAtomicInstallerError.invalidPath
        }

        var directoryFD = Darwin.open("/", directoryFlags)
        guard directoryFD >= 0 else {
            throw DriverInstallAtomicInstallerError.openDirectoryFailed(errno)
        }
        defer { Darwin.close(directoryFD) }

        for component in targetParts.dropLast() {
            let nextFD = component.withCString {
                Darwin.openat(directoryFD, $0, directoryFlags)
            }
            guard nextFD >= 0 else {
                throw DriverInstallAtomicInstallerError.openDirectoryFailed(errno)
            }

            var info = stat()
            guard Darwin.fstat(nextFD, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(nextFD)
                throw DriverInstallAtomicInstallerError.directoryNotTrusted
            }
            if requireRootOwnership {
                guard info.st_uid == 0, (info.st_mode & 0o022) == 0 else {
                    Darwin.close(nextFD)
                    throw DriverInstallAtomicInstallerError.directoryNotTrusted
                }
            }
            Darwin.close(directoryFD)
            directoryFD = nextFD
        }

        func evidence(_ name: String) throws -> RecoveryFileEvidence? {
            try Self.recoveryEvidenceAt(
                directoryFD: directoryFD,
                name: name,
                requireRootOwnership: requireRootOwnership
            )
        }

        func matches(
            _ item: RecoveryFileEvidence?,
            hash: String,
            size: Int64,
            device: UInt64,
            inode: UInt64
        ) -> Bool {
            guard let item else { return false }
            return item.sha256 == hash.lowercased() &&
                item.size == size &&
                item.device == device &&
                item.inode == inode
        }

        let temporaryEvidence = try evidence(temporaryName)

        // 备份在整个恢复事务期间都必须保持原始内容，不能只在首次执行时验证。
        guard let backupEvidence = try evidence(backupName),
              backupEvidence.sha256 == expectedBackupSHA256.lowercased(),
              backupEvidence.size == expectedBackupSize else {
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }

        if stage == .intentRecorded {
            // 尚未登记恢复临时文件身份：必须确认临时路径不存在。
            // 若存在身份未知的文件，拒绝接管或删除。
            guard temporaryEvidence == nil else {
                throw DriverInstallAtomicInstallerError.targetStateChanged
            }
            return
        }

        let targetEvidence = try evidence(targetName)
        let targetInstalled = matches(
            targetEvidence,
            hash: installed.sha256,
            size: installed.size,
            device: installed.device,
            inode: installed.inode
        )
        let targetRestored = matches(
            targetEvidence,
            hash: restoredSHA256,
            size: restoredSize,
            device: restoredDevice,
            inode: restoredInode
        )
        let temporaryInstalled = matches(
            temporaryEvidence,
            hash: installed.sha256,
            size: installed.size,
            device: installed.device,
            inode: installed.inode
        )
        let temporaryRestored = matches(
            temporaryEvidence,
            hash: restoredSHA256,
            size: restoredSize,
            device: restoredDevice,
            inode: restoredInode
        )

        switch stage {
        case .intentRecorded:
            throw DriverInstallAtomicInstallerError.targetStateChanged

        case .temporaryReady:
            if targetInstalled && temporaryRestored {
                // 交换尚未发生。只有两侧身份都匹配才执行 RENAME_SWAP。
                let result = temporaryName.withCString { temporary in
                    targetName.withCString { target in
                        Darwin.renameatx_np(
                            directoryFD, temporary,
                            directoryFD, target,
                            UInt32(RENAME_SWAP)
                        )
                    }
                }
                guard result == 0 else {
                    throw DriverInstallAtomicInstallerError.atomicOperationFailed(errno)
                }
                guard Darwin.fsync(directoryFD) == 0 else {
                    throw DriverInstallAtomicInstallerError.synchronizeFailed(errno)
                }

                guard matches(
                    try evidence(targetName),
                    hash: restoredSHA256,
                    size: restoredSize,
                    device: restoredDevice,
                    inode: restoredInode
                ), matches(
                    try evidence(temporaryName),
                    hash: installed.sha256,
                    size: installed.size,
                    device: installed.device,
                    inode: installed.inode
                ) else {
                    throw DriverInstallAtomicInstallerError.targetStateChanged
                }
            } else if targetRestored && temporaryInstalled {
                // 原子交换已经发生，只是 Journal 尚未推进阶段。
                guard Darwin.fsync(directoryFD) == 0 else {
                    throw DriverInstallAtomicInstallerError.synchronizeFailed(errno)
                }
            } else {
                throw DriverInstallAtomicInstallerError.targetStateChanged
            }

        case .targetMutated:
            guard targetRestored else {
                throw DriverInstallAtomicInstallerError.targetStateChanged
            }
            if temporaryEvidence != nil {
                guard temporaryInstalled else {
                    throw DriverInstallAtomicInstallerError.targetStateChanged
                }
                let result = temporaryName.withCString {
                    Darwin.unlinkat(directoryFD, $0, 0)
                }
                guard result == 0 else {
                    throw DriverInstallAtomicInstallerError.cleanupFailed(errno)
                }
            }
            guard Darwin.fsync(directoryFD) == 0 else {
                throw DriverInstallAtomicInstallerError.synchronizeFailed(errno)
            }

        case .cleanupComplete:
            guard targetRestored, temporaryEvidence == nil else {
                throw DriverInstallAtomicInstallerError.targetStateChanged
            }
            guard Darwin.fsync(directoryFD) == 0 else {
                throw DriverInstallAtomicInstallerError.synchronizeFailed(errno)
            }
        }
    }

    private static func recoveryEvidenceAt(
        directoryFD: Int32,
        name: String,
        requireRootOwnership: Bool
    ) throws -> RecoveryFileEvidence? {
        let fd = name.withCString {
            Darwin.openat(directoryFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }
        defer { Darwin.close(fd) }

        var before = stat()
        guard Darwin.fstat(fd, &before) == 0,
              (before.st_mode & S_IFMT) == S_IFREG,
              (!requireRootOwnership || before.st_uid == 0) else {
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBufferPointer {
                Darwin.read(fd, $0.baseAddress, $0.count)
            }
            guard count >= 0 else {
                throw DriverInstallAtomicInstallerError.readFailed(errno)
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
            throw DriverInstallAtomicInstallerError.sourceChanged
        }

        var pathInfo = stat()
        let result = name.withCString {
            Darwin.fstatat(directoryFD, $0, &pathInfo, AT_SYMLINK_NOFOLLOW)
        }
        guard result == 0,
              pathInfo.st_dev == after.st_dev,
              pathInfo.st_ino == after.st_ino else {
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }

        let hash = hasher.finalize()
            .map { String(format: "%02x", $0) }
            .joined()
        return RecoveryFileEvidence(
            sha256: hash,
            size: Int64(after.st_size),
            device: UInt64(after.st_dev),
            inode: UInt64(after.st_ino)
        )
    }

    private static func verifyInstalledTarget(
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
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }

        let actualHash = try hashFileAt(
            directoryFD: directoryFD,
            name: targetName
        )
        guard actualHash == installed.sha256 else {
            throw DriverInstallAtomicInstallerError.targetStateChanged
        }
    }
}
