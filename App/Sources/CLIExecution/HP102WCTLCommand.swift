import Foundation

/// Fixed subcommands supported by the privileged CLI transport layer.
/// Read-only commands never request administrator authorization.
/// Write commands require root, explicit per-operation user authorization,
/// and ephemeral in-process plan derivation/revalidation in the CLI.
enum HP102WCTLCommand: String, Codable, Sendable, CaseIterable {
    case version
    case diagnose
    case preflight
    case applyInstall = "apply-install"
    case repairFilter = "repair-filter"
    case upgradeFilter = "upgrade-filter"
    case restorePPD = "restore-ppd"
    case removeQueue = "remove-queue"
    case repairQueueState = "repair-queue-state"
    case removeFilter = "remove-filter"
    case uninstall

    var requiresRoot: Bool {
        switch self {
        case .version, .diagnose, .preflight:
            return false
        case .applyInstall, .repairFilter, .upgradeFilter, .restorePPD,
             .removeQueue, .repairQueueState, .removeFilter, .uninstall:
            return true
        }
    }

    var isReadOnly: Bool { !requiresRoot }

    /// Commands accepted by the current CLI build for read-only execution.
    static let implementedReadOnlyCommands: Set<HP102WCTLCommand> = [
        .version, .diagnose, .preflight
    ]

    /// Write commands implemented by the current CLI. They remain policy-gated and
    /// require explicit per-operation authorization before execution.
    static let implementedWriteCommands: Set<HP102WCTLCommand> = [
        .applyInstall, .repairFilter, .upgradeFilter, .restorePPD,
        .removeQueue, .repairQueueState, .removeFilter, .uninstall
    ]
}
