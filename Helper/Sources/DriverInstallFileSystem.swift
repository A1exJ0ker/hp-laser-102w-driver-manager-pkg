import Foundation
import Darwin

enum DriverInstallFileSystemError: Error {
    case invalidPath
    case openDirectoryFailed(Int32)
    case directoryNotTrusted(String)
    case inspectTargetFailed(Int32)
    case targetIsNotRegularFile
    case targetNotTrusted
    case targetChangedDuringOpen
    case openTargetFailed(Int32)
}

struct DriverInstallFileMetadata: Equatable {
    let device: UInt64
    let inode: UInt64
    let owner: UInt32
    let group: UInt32
    let mode: UInt16
    let size: Int64
}

enum DriverInstallTargetState: Equatable {
    case missing
    case existing(DriverInstallFileMetadata)
}

enum DriverInstallFileSystem {
    private static let directoryFlags =
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    private static let fileFlags =
        O_RDONLY | O_NOFOLLOW | O_CLOEXEC

    /// Internal path-based primitive, also used by isolated unit tests.
    static func inspect(
        path: String,
        requireRootOwnership: Bool
    ) throws -> DriverInstallTargetState {
        guard path.hasPrefix("/"),
              !path.hasSuffix("/"),
              !path.contains("//") else {
            throw DriverInstallFileSystemError.invalidPath
        }

        let components = path.split(
            separator: "/",
            omittingEmptySubsequences: false
        ).dropFirst().map(String.init)

        guard components.count >= 2,
              components.allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".."
              }) else {
            throw DriverInstallFileSystemError.invalidPath
        }

        let leaf = components[components.count - 1]
        let parentComponents = components.dropLast()

        var directoryFD = Darwin.open("/", directoryFlags)
        guard directoryFD >= 0 else {
            throw DriverInstallFileSystemError.openDirectoryFailed(errno)
        }

        for component in parentComponents {
            let nextFD = component.withCString {
                Darwin.openat(directoryFD, $0, directoryFlags)
            }

            guard nextFD >= 0 else {
                let errorCode = errno
                Darwin.close(directoryFD)
                throw DriverInstallFileSystemError.openDirectoryFailed(errorCode)
            }

            var directoryInfo = stat()
            guard Darwin.fstat(nextFD, &directoryInfo) == 0,
                  (directoryInfo.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(nextFD)
                Darwin.close(directoryFD)
                throw DriverInstallFileSystemError.directoryNotTrusted(component)
            }

            if requireRootOwnership {
                guard directoryInfo.st_uid == 0,
                      (directoryInfo.st_mode & 0o022) == 0 else {
                    Darwin.close(nextFD)
                    Darwin.close(directoryFD)
                    throw DriverInstallFileSystemError.directoryNotTrusted(component)
                }
            }

            Darwin.close(directoryFD)
            directoryFD = nextFD
        }

        defer {
            Darwin.close(directoryFD)
        }

        var targetInfo = stat()
        let statResult = leaf.withCString {
            Darwin.fstatat(
                directoryFD,
                $0,
                &targetInfo,
                AT_SYMLINK_NOFOLLOW
            )
        }

        if statResult != 0 {
            let errorCode = errno
            if errorCode == ENOENT {
                return .missing
            }
            throw DriverInstallFileSystemError.inspectTargetFailed(errorCode)
        }

        guard (targetInfo.st_mode & S_IFMT) == S_IFREG else {
            throw DriverInstallFileSystemError.targetIsNotRegularFile
        }

        let targetFD = leaf.withCString {
            Darwin.openat(directoryFD, $0, fileFlags)
        }

        guard targetFD >= 0 else {
            throw DriverInstallFileSystemError.openTargetFailed(errno)
        }

        defer {
            Darwin.close(targetFD)
        }

        var openedInfo = stat()
        guard Darwin.fstat(targetFD, &openedInfo) == 0,
              (openedInfo.st_mode & S_IFMT) == S_IFREG else {
            throw DriverInstallFileSystemError.targetIsNotRegularFile
        }

        guard targetInfo.st_dev == openedInfo.st_dev,
              targetInfo.st_ino == openedInfo.st_ino else {
            throw DriverInstallFileSystemError.targetChangedDuringOpen
        }

        if requireRootOwnership {
            guard openedInfo.st_uid == 0,
                  (openedInfo.st_mode & 0o022) == 0 else {
                throw DriverInstallFileSystemError.targetNotTrusted
            }
        }

        return .existing(
            DriverInstallFileMetadata(
                device: UInt64(openedInfo.st_dev),
                inode: UInt64(openedInfo.st_ino),
                owner: UInt32(openedInfo.st_uid),
                group: UInt32(openedInfo.st_gid),
                mode: UInt16(openedInfo.st_mode & 0o7777),
                size: Int64(openedInfo.st_size)
            )
        )
    }
}
