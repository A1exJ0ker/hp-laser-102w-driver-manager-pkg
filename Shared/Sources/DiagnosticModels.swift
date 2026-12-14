import Foundation

enum DiagnosticStatus: String, Codable, Sendable {
    case normal
    case warning
    case abnormal
    case notInstalled
    case unableToCheck
}

struct DiagnosticItem: Codable, Sendable, Identifiable {
    let id: String
    let title: String
    let status: DiagnosticStatus
    let summary: String
    let details: String
    let expected: String?
    let actual: String?
    let impact: String?
    let recommendation: String?
}

struct DiagnosticReport: Codable, Sendable {
    let generatedAt: Date
    let overallStatus: DiagnosticStatus
    let items: [DiagnosticItem]
    var bundledDriverVersion: String? = nil
    var installation: DiagnosticInstallationStatus? = nil
    var canRestoreMissingPPD: Bool? = nil

    func forExport() -> DiagnosticReport {
        let exportItems = items.map {
            DiagnosticItem(
                id: $0.id, title: $0.title, status: $0.status,
                summary: $0.title, details: "", expected: nil, actual: nil,
                impact: nil, recommendation: nil
            )
        }
        return DiagnosticReport(
            generatedAt: generatedAt, overallStatus: overallStatus,
            items: exportItems, bundledDriverVersion: bundledDriverVersion,
            installation: installation,
            canRestoreMissingPPD: canRestoreMissingPPD
        )
    }
}

struct DiagnosticInstallationStatus: Codable, Sendable {
    let status: InstallExecutionGateStatus
    let canExecute: Bool
    let checkedAt: Date
    let recoveryStatus: DriverInstallRecoveryStatus?
    let recoveryPhase: String?
}
