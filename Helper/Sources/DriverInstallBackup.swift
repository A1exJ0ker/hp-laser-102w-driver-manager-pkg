import Foundation
import Darwin
import CryptoKit

enum DriverInstallBackupError: Error {
    case invalidPath
    case invalidExpectedHash
    case openDirectoryFailed(Int32)
    case directoryNotTrusted(String)
    case inspectSourceFailed(Int32)
    case sourceNotRegular
    case sourceChanged
    case openSourceFailed(Int32)
    case createBackupFailed(Int32)
    case readFailed(Int32)
    case writeFailed(Int32)
    case sourceHashMismatch
    case backupHashMismatch
    case metadataUpdateFailed(Int32)
    case synchronizeFailed(Int32)
}

struct DriverInstallBackupResult: Equatable {
    let backupPath: String
    let sha256: String
    let size: Int64
}

enum DriverInstallBackup {
    private static let directoryFlags =
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    private static let sourceFlags =
        O_RDONLY | O_NOFOLLOW | O_CLOEXEC

    static func create(
        sourcePath: String,
        expectedSHA256: String,
        requireRootOwnership: Bool,
        backupName: String? = nil
    ) throws -> DriverInstallBackupResult {
        guard expectedSHA256.count == 64,
              expectedSHA256.allSatisfy({
                  $0.isHexDigit
              }) else {
            throw DriverInstallBackupError.invalidExpectedHash
        }

        guard sourcePath.hasPrefix("/"),
              !sourcePath.hasSuffix("/"),
              !sourcePath.contains("//") else {
            throw DriverInstallBackupError.invalidPath
        }

        let components = sourcePath.split(separator: "/").map(String.init)

        guard components.count >= 2,
              components.allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }) else {
            throw DriverInstallBackupError.invalidPath
        }

        let leaf = components.last!
        let parentComponents = components.dropLast()

        var directoryFD = Darwin.open("/", directoryFlags)
        guard directoryFD >= 0 else {
            throw DriverInstallBackupError.openDirectoryFailed(errno)
        }

        defer { Darwin.close(directoryFD) }

        for component in parentComponents {
            let nextFD = component.withCString {
                Darwin.openat(directoryFD, $0, directoryFlags)
            }

            guard nextFD >= 0 else {
                throw DriverInstallBackupError.openDirectoryFailed(errno)
            }

            var info = stat()
            guard Darwin.fstat(nextFD, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(nextFD)
                throw DriverInstallBackupError.directoryNotTrusted(component)
            }

            if requireRootOwnership {
                guard info.st_uid == 0,
                      (info.st_mode & 0o022) == 0 else {
                    Darwin.close(nextFD)
                    throw DriverInstallBackupError.directoryNotTrusted(component)
                }
            }

            Darwin.close(directoryFD)
            directoryFD = nextFD
        }

        var pathInfo = stat()
        let statResult = leaf.withCString {
            Darwin.fstatat(
                directoryFD,
                $0,
                &pathInfo,
                AT_SYMLINK_NOFOLLOW
            )
        }

        guard statResult == 0 else {
            throw DriverInstallBackupError.inspectSourceFailed(errno)
        }

        guard (pathInfo.st_mode & S_IFMT) == S_IFREG else {
            throw DriverInstallBackupError.sourceNotRegular
        }

        let sourceFD = leaf.withCString {
            Darwin.openat(directoryFD, $0, sourceFlags)
        }

        guard sourceFD >= 0 else {
            throw DriverInstallBackupError.openSourceFailed(errno)
        }

        defer { Darwin.close(sourceFD) }

        var sourceBefore = stat()
        guard Darwin.fstat(sourceFD, &sourceBefore) == 0,
              (sourceBefore.st_mode & S_IFMT) == S_IFREG else {
            throw DriverInstallBackupError.sourceNotRegular
        }

        guard pathInfo.st_dev == sourceBefore.st_dev,
              pathInfo.st_ino == sourceBefore.st_ino else {
            throw DriverInstallBackupError.sourceChanged
        }

        if requireRootOwnership {
            guard sourceBefore.st_uid == 0,
                  (sourceBefore.st_mode & 0o022) == 0 else {
                throw DriverInstallBackupError.sourceNotRegular
            }
        }

        let selectedBackupName = backupName
            ?? ".\(leaf).backup.\(UUID().uuidString)"

        let backupPrefix = ".\(leaf).backup."
        guard selectedBackupName.hasPrefix(backupPrefix),
              !selectedBackupName.contains("/"),
              !selectedBackupName.contains("\\"),
              UUID(uuidString: String(selectedBackupName.dropFirst(backupPrefix.count))) != nil else {
            throw DriverInstallBackupError.invalidPath
        }

        let backupFD = selectedBackupName.withCString {
            Darwin.openat(
                directoryFD,
                $0,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                mode_t(0o600)
            )
        }

        guard backupFD >= 0 else {
            throw DriverInstallBackupError.createBackupFailed(errno)
        }

        var keepBackup = false
        defer {
            Darwin.close(backupFD)
            if !keepBackup {
                selectedBackupName.withCString {
                    _ = Darwin.unlinkat(directoryFD, $0, 0)
                }
            }
        }

        var sourceHasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var copiedSize: Int64 = 0

        while true {
            let count = buffer.withUnsafeMutableBufferPointer {
                Darwin.read(sourceFD, $0.baseAddress, $0.count)
            }

            if count < 0 {
                throw DriverInstallBackupError.readFailed(errno)
            }

            if count == 0 { break }

            sourceHasher.update(data: Data(buffer[0..<count]))

            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBufferPointer {
                    Darwin.write(
                        backupFD,
                        $0.baseAddress!.advanced(by: offset),
                        count - offset
                    )
                }

                guard written > 0 else {
                    throw DriverInstallBackupError.writeFailed(
                        written < 0 ? errno : EIO
                    )
                }

                offset += written
            }

            copiedSize += Int64(count)
        }

        let sourceHash = sourceHasher.finalize()
            .map { String(format: "%02x", $0) }
            .joined()

        guard sourceHash == expectedSHA256.lowercased() else {
            throw DriverInstallBackupError.sourceHashMismatch
        }

        var sourceAfter = stat()
        guard Darwin.fstat(sourceFD, &sourceAfter) == 0,
              sourceBefore.st_dev == sourceAfter.st_dev,
              sourceBefore.st_ino == sourceAfter.st_ino,
              sourceBefore.st_size == sourceAfter.st_size,
              sourceBefore.st_uid == sourceAfter.st_uid,
              sourceBefore.st_gid == sourceAfter.st_gid,
              sourceBefore.st_mode == sourceAfter.st_mode,
              sourceBefore.st_mtimespec.tv_sec == sourceAfter.st_mtimespec.tv_sec,
              sourceBefore.st_mtimespec.tv_nsec == sourceAfter.st_mtimespec.tv_nsec,
              copiedSize == Int64(sourceAfter.st_size) else {
            throw DriverInstallBackupError.sourceChanged
        }

        if requireRootOwnership {
            guard Darwin.fchown(
                backupFD,
                sourceBefore.st_uid,
                sourceBefore.st_gid
            ) == 0 else {
                throw DriverInstallBackupError.metadataUpdateFailed(errno)
            }
        }

        guard Darwin.fchmod(
            backupFD,
            sourceBefore.st_mode & 0o7777
        ) == 0 else {
            throw DriverInstallBackupError.metadataUpdateFailed(errno)
        }

        guard Darwin.fsync(backupFD) == 0 else {
            throw DriverInstallBackupError.synchronizeFailed(errno)
        }

        // Reopen the completed backup and verify its actual contents.
        let verifyFD = selectedBackupName.withCString {
            Darwin.openat(directoryFD, $0, sourceFlags)
        }

        guard verifyFD >= 0 else {
            throw DriverInstallBackupError.backupHashMismatch
        }

        defer { Darwin.close(verifyFD) }

        var backupHasher = SHA256()
        var verifyBuffer = [UInt8](repeating: 0, count: 64 * 1024)
        var verifiedSize: Int64 = 0

        while true {
            let count = verifyBuffer.withUnsafeMutableBufferPointer {
                Darwin.read(verifyFD, $0.baseAddress, $0.count)
            }

            if count < 0 {
                throw DriverInstallBackupError.readFailed(errno)
            }

            if count == 0 { break }

            backupHasher.update(data: Data(verifyBuffer[0..<count]))
            verifiedSize += Int64(count)
        }

        let backupHash = backupHasher.finalize()
            .map { String(format: "%02x", $0) }
            .joined()

        guard backupHash == expectedSHA256.lowercased(),
              verifiedSize == copiedSize else {
            throw DriverInstallBackupError.backupHashMismatch
        }

        guard Darwin.fsync(directoryFD) == 0 else {
            throw DriverInstallBackupError.synchronizeFailed(errno)
        }

        keepBackup = true

        return DriverInstallBackupResult(
            backupPath: (sourcePath as NSString)
                .deletingLastPathComponent + "/" + selectedBackupName,
            sha256: backupHash,
            size: verifiedSize
        )
    }
}
