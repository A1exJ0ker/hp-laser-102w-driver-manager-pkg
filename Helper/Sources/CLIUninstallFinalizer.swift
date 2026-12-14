import Foundation

enum CLIUninstallFinalizer {

    static func schedule(
        cliPath: String,
        expectedSHA256: String,
        parentPID: Int32,
        expectedInstallRoot: URL = AppResourceLocator.pkgInstallRoot,
        expectedBinPath: URL = AppResourceLocator.pkgInstallRoot
            .appendingPathComponent("bin", isDirectory: true),
        fileManager: FileManager = .default
    ) throws {
        let cliURL = URL(fileURLWithPath: cliPath).standardizedFileURL
        guard cliURL.path == AppResourceLocator.pkgCLIPath,
              cliURL.path == expectedBinPath.appendingPathComponent("hp102wctl").path else {
            throw CLIUninstallFinalizerError.unexpectedPath(cliURL.path)
        }
        let root = expectedInstallRoot.standardizedFileURL
        let bin = expectedBinPath.standardizedFileURL
        guard bin == root.appendingPathComponent("bin", isDirectory: true) else {
            throw CLIUninstallFinalizerError.unexpectedPath(bin.path)
        }
        guard let currentHash = DriverResourceIntegrity.sha256(of: cliURL),
              currentHash == expectedSHA256 else {
            throw CLIUninstallFinalizerError.hashMismatch(cliURL.path)
        }

        let script = cleanupScript(
            cliPath: cliURL.path,
            expectedSHA256: expectedSHA256,
            installRoot: root.path,
            binPath: bin.path,
            parentPID: parentPID
        )

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    static func cleanupScript(
        cliPath: String,
        expectedSHA256: String,
        installRoot: String,
        binPath: String,
        parentPID: Int32
    ) -> String {
        let quotedCLI = shellQuote(cliPath)
        let quotedHash = shellQuote(expectedSHA256)
        let quotedRoot = shellQuote(installRoot)
        let quotedBin = shellQuote(binPath)
        return """
        while /bin/kill -0 \(parentPID) >/dev/null 2>&1; do /bin/sleep 0.2; done
        TMP_HASH=$(/usr/bin/mktemp /tmp/hp102w-finalizer-hash.XXXXXX) || exit 0
        trap '/bin/rm -f "$TMP_HASH"' EXIT
        /usr/bin/shasum -a 256 \(quotedCLI) 2>/dev/null | /usr/bin/awk '{print $1}' > "$TMP_HASH"
        if [ "$(/bin/cat "$TMP_HASH" 2>/dev/null)" = \(quotedHash) ]; then
            /bin/rm -f \(quotedCLI)
            /bin/rmdir \(quotedBin) 2>/dev/null || true
            /bin/rmdir \(quotedRoot) 2>/dev/null || true
        fi
        """
    }

    static func removeVerifiedCLI(
        atPath path: String,
        expectedSHA256: String,
        expectedPath: String = AppResourceLocator.pkgCLIPath,
        fileManager: FileManager = .default
    ) throws {
        let cliURL = URL(fileURLWithPath: path).standardizedFileURL
        guard cliURL.path == URL(fileURLWithPath: expectedPath).standardizedFileURL.path else {
            throw CLIUninstallFinalizerError.unexpectedPath(cliURL.path)
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: cliURL.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw CLIUninstallFinalizerError.cliMissing(cliURL.path)
        }

        guard DriverResourceIntegrity.sha256(of: cliURL) == expectedSHA256 else {
            throw CLIUninstallFinalizerError.hashMismatch(cliURL.path)
        }

        try fileManager.removeItem(at: cliURL)
    }

    static func removeEmptyInstallRoot(
        at rootURL: URL = AppResourceLocator.pkgInstallRoot,
        fileManager: FileManager = .default
    ) throws {
        let root = rootURL.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return
        }

        let remaining = try fileManager.contentsOfDirectory(atPath: root.path)
        guard remaining.isEmpty else {
            throw CLIUninstallFinalizerError.installRootNotEmpty(
                path: root.path,
                remaining: remaining.sorted()
            )
        }

        try fileManager.removeItem(at: root)
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

enum CLIUninstallFinalizerError: LocalizedError {
    case unexpectedPath(String)
    case cliMissing(String)
    case hashMismatch(String)
    case installRootNotEmpty(path: String, remaining: [String])

    var errorDescription: String? {
        switch self {
        case .unexpectedPath(let path):
            return "拒绝清理非固定 CLI 路径：\(path)"
        case .cliMissing(let path):
            return "收尾时固定 CLI 已不存在：\(path)"
        case .hashMismatch(let path):
            return "固定 CLI 摘要校验失败，已保留：\(path)"
        case .installRootNotEmpty(let path, let remaining):
            return "安装目录仍有内容，已保留：\(path)（\(remaining.joined(separator: ", "))）"
        }
    }
}
