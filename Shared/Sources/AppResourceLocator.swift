import Foundation

enum AppResourceLocator {

    static let pkgInstallRoot = URL(
        fileURLWithPath: "/Library/Printers/HP-Laser-102w",
        isDirectory: true
    )

    static let pkgDriverRoot = pkgInstallRoot
        .appendingPathComponent("Drivers/HP-Laser-102w", isDirectory: true)
        .standardizedFileURL

    static let pkgCLIPath = "/Library/Printers/HP-Laser-102w/bin/hp102wctl"

    static func locateAppResources() -> URL? {
        let executableURL: URL

        if let bundleExecutable = Bundle.main.executableURL {
            executableURL = bundleExecutable
        } else if let argument = CommandLine.arguments.first {
            executableURL = URL(fileURLWithPath: argument)
        } else {
            return nil
        }

        let resolvedExecutable = executableURL
            .resolvingSymlinksInPath()
            .standardizedFileURL

        let macOSDirectory = resolvedExecutable.deletingLastPathComponent()

        guard macOSDirectory.lastPathComponent == "MacOS" else {
            return nil
        }

        let contentsDirectory = macOSDirectory.deletingLastPathComponent()

        guard contentsDirectory.lastPathComponent == "Contents" else {
            return nil
        }

        let resources = contentsDirectory
            .appendingPathComponent("Resources", isDirectory: true)
            .standardizedFileURL

        return existingDirectory(at: resources)
    }

    static func locateBundledDriverRoot() -> URL? {
        guard let resources = locateAppResources() else {
            return nil
        }
        return resources
            .appendingPathComponent("Drivers/HP-Laser-102w", isDirectory: true)
            .standardizedFileURL
    }

    static func locatePKGDriverRoot() -> URL? {
        existingDirectory(at: pkgDriverRoot)
    }

    static func locateDriverRoot(preferPKG: Bool = false) -> URL? {
        let bundled = locateBundledDriverRoot()
        let pkg = locatePKGDriverRoot()
        return preferPKG ? (pkg ?? bundled) : (bundled ?? pkg)
    }

    private static func existingDirectory(at url: URL) -> URL? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: url.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            return nil
        }
        return url.standardizedFileURL
    }
}
