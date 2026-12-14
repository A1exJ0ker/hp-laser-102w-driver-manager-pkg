import Foundation
import CryptoKit
import Darwin

/// Shared integrity primitives and compile-time trusted resource identities.
enum DriverResourceIntegrity {

    // MARK: - Trusted product identity

    static let expectedDriverID = "hp-laser-102w"

    static let expectedMinimumMacOSVersion =
        ProductIdentity.minimumMacOSVersion

    static let expectedFilterPath =
        "arm64/rastertoqpdl"

    static let expectedPPDPath =
        "PPD/HP-Laser-102w.ppd"

    static let expectedFilterInstallPath =
        "/usr/local/libexec/cups/filter/rastertoqpdl"

    static let expectedCUPSFilterPath =
        "/usr/local/libexec/cups/filter/rastertoqpdl"

    // MARK: - Trusted resource hashes

    static let expectedFilterSHA256 =
        "ed253f2635016ac09815506d83cfd15a7d4f9db2318f65032e667b1604dfb4b0"

    static let expectedPPDSHA256 =
        "181eec621b0ec3cfbd4a503e08f17755fac69fb28c2cda2e312ad1c502671475"

    // MARK: - Manifest decoding and validation

    static func decodeManifest(from data: Data) throws -> DriverManifest {
        try JSONDecoder().decode(DriverManifest.self, from: data)
    }

    /// Returns every detected mismatch against the compile-time product
    /// configuration. An empty array means the manifest is trusted.
    static func manifestValidationErrors(
        _ manifest: DriverManifest
    ) -> [String] {
        var errors: [String] = []

        if manifest.schemaVersion != 1 {
            errors.append("schema_version 不匹配")
        }

        if manifest.driver.id != expectedDriverID {
            errors.append("driver.id 不匹配")
        }

        if !manifest.driver.supportedModels.contains("HP Laser 102w") {
            errors.append("driver.supported_models 不包含 HP Laser 102w")
        }

        if !manifest.driver.architecture.contains("arm64") {
            errors.append("driver.architecture 不包含 arm64")
        }

        if manifest.driver.minimumMacOS != expectedMinimumMacOSVersion {
            errors.append("driver.minimum_macos 不匹配")
        }

        if manifest.filter.filename != "rastertoqpdl" {
            errors.append("filter.filename 不匹配")
        }

        if manifest.filter.path != expectedFilterPath {
            errors.append("filter.path 不匹配")
        }

        if manifest.filter.format != "Mach-O" {
            errors.append("filter.format 不匹配")
        }

        if manifest.filter.architecture != "arm64" {
            errors.append("filter.architecture 不匹配")
        }

        if manifest.filter.installPath != expectedFilterInstallPath {
            errors.append("filter.install_path 不匹配")
        }

        if manifest.ppd.filename != "HP-Laser-102w.ppd" {
            errors.append("ppd.filename 不匹配")
        }

        if manifest.ppd.path != expectedPPDPath {
            errors.append("ppd.path 不匹配")
        }

        if manifest.ppd.cupsFilterPath != expectedCUPSFilterPath {
            errors.append("ppd.cups_filter_path 不匹配")
        }

        if !isValidSHA256(manifest.filter.sha256) {
            errors.append("filter.sha256 格式无效")
        } else if manifest.filter.sha256 != expectedFilterSHA256 {
            errors.append("filter.sha256 与编译期可信值不匹配")
        }

        if !isValidSHA256(manifest.ppd.sha256) {
            errors.append("ppd.sha256 格式无效")
        } else if manifest.ppd.sha256 != expectedPPDSHA256 {
            errors.append("ppd.sha256 与编译期可信值不匹配")
        }

        return errors
    }

    static func isTrustedResourceHash(
        _ actualHash: String?,
        expectedHash: String
    ) -> Bool {
        actualHash == expectedHash
    }

    // MARK: - SHA256

    static func isValidSHA256(_ value: String) -> Bool {
        guard value.utf8.count == 64 else {
            return false
        }

        return value.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) ||
            (byte >= 65 && byte <= 70) ||
            (byte >= 97 && byte <= 102)
        }
    }

    /// Calculates SHA256 incrementally without loading the whole file.
    static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }

        defer {
            try? handle.close()
        }

        var hasher = SHA256()

        do {
            while true {
                guard let data = try handle.read(upToCount: 1024 * 1024),
                      !data.isEmpty else {
                    break
                }

                hasher.update(data: data)
            }

            let digest = hasher.finalize()

            return digest.map {
                String(format: "%02x", $0)
            }.joined()
        } catch {
            return nil
        }
    }

    // MARK: - Filesystem safety

    private enum PathObject {
        case regularFile
        case directory
        case other
    }

    /// Checks every path component with lstat.
    /// No symbolic links are followed or accepted.
    static func isRegularFileWithoutSymlink(_ url: URL) -> Bool {
        // Foundation can turn /private/etc into /etc when standardizing a
        // file URL. Check the exact path that the caller will open.
        let components = url.pathComponents

        guard url.isFileURL,
              url.path.hasPrefix("/"),
              components.count >= 2,
              !components.contains("."),
              !components.contains("..") else {
            return false
        }

        var current = URL(fileURLWithPath: "/")

        guard inspectPathObject(current) == .directory else {
            return false
        }

        for (index, component) in components.dropFirst().enumerated() {
            current.appendPathComponent(component)

            let isLast = index == components.count - 2
            let object = inspectPathObject(current)

            if isLast {
                guard object == .regularFile else {
                    return false
                }
            } else {
                guard object == .directory else {
                    return false
                }
            }
        }

        return true
    }

    private static func inspectPathObject(_ url: URL) -> PathObject? {
        var info = stat()

        let result = url.path.withCString { path in
            Darwin.lstat(path, &info)
        }

        guard result == 0 else {
            return nil
        }

        let fileType = info.st_mode & mode_t(S_IFMT)

        if fileType == mode_t(S_IFREG) {
            return .regularFile
        }

        if fileType == mode_t(S_IFDIR) {
            return .directory
        }

        return .other
    }
}
