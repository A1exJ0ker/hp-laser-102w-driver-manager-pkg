import Foundation

enum InstallExecutionSnapshotError: LocalizedError, Equatable, Sendable {
    case planExpired
    case configurationChanged
    case connectionNotConfirmed(String)

    var errorDescription: String? {
        switch self {
        case .planExpired:
            return "安装计划已过期，请重新检查安装条件。"
        case .configurationChanged:
            return "打印机配置已变更，请重新检查安装条件。"
        case .connectionNotConfirmed(let detail):
            return "写入前无法确认打印机连接：\(detail)。请确认打印机已开机，并重新检查安装条件。"
        }
    }
}

enum InstallExecutionSnapshotGuard {
    /// 管理员授权前的最后一道 App 侧校验。CLI 仍会在 root 进程内根据
    /// 收到的快照重新生成计划；这里保证传给 CLI 的快照确实带有刚完成的
    /// IPP 连接确认，且与用户确认的计划一致。
    static func validate(
        plan: InstallPlan,
        snapshot: InstallConfigurationSnapshot,
        now: Date = Date()
    ) throws {
        guard now < plan.expiresAt else {
            throw InstallExecutionSnapshotError.planExpired
        }
        guard plan.matches(configuration: snapshot) else {
            throw InstallExecutionSnapshotError.configurationChanged
        }
        guard snapshot.connectionState?.identityConfirmation == true else {
            throw InstallExecutionSnapshotError.connectionNotConfirmed(
                snapshot.connectionState?.displayMessage ?? "尚未检测打印机连接"
            )
        }
    }
}
