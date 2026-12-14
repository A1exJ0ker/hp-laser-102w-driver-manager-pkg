import Foundation

/// 安装后只读验证层（固定 CLI 私有）。
///
/// 设计约束：
/// - 只读取系统当前状态，绝不修改文件、队列或 CUPS 配置。
/// - 所有外部命令都经注入的 `CUPSCommandRunner`，且只使用 /usr/bin/lpstat
///   的只读参数 `-r` / `-p <name>` / `-p <name> -l` / `-v <name>`。
///   本文件不接受任何写命令或写参数。
/// - 不接收安装退出码作为证据；只认读回的状态。
/// - 不发起主动 IPP 网络探测；打印连接交由连接检测模块单独判断。
enum PostInstallVerifier {

    // MARK: - Expected state derived from the plan

    private struct ExpectedState {
        let queueName: String
        let deviceURI: String
        let filterPath: String
        let filterHash: String
        let ppdHash: String
    }

    private static let scopeItemID = "postInstall.scope"

    private static let keyItemIDs: Set<String> = [
        "postInstall.filter.hash",
        "postInstall.queue.exists",
        "postInstall.queue.deviceURI",
        "postInstall.queue.enabled",
        "postInstall.cups.scheduler"
    ]

    // MARK: - Entry point

    /// 读取系统真实状态并与计划中的期望值逐项比对。
    ///
    /// - Parameters:
    ///   - plan: 由预检生成并已登记的安装计划。
    ///   - configuration: 固定 CLI 参数构造的当前配置快照。
    ///   - runner: 只注入 lpstat 能力；生产默认进程 runner，测试使用 mock。
    ///   - hashProvider: 只读摘要计算；测试可注入确定性结果。
    /// - Returns: 只反映只读证据的核验报告，不声称真实打印成功。
    static func verify(
        plan: InstallPlan,
        configuration: InstallConfigurationSnapshot,
        runner: CUPSCommandRunner = CUPSQueueConfigurator.processRunner(),
        hashProvider: (URL) -> String? = DriverResourceIntegrity.sha256(of:),
        checkPPDSettings: ((String) -> Bool?)? = nil
    ) -> PostInstallVerificationReport {
        let expected = deriveExpectedState(plan: plan, configuration: configuration)
        var items: [PostInstallCheckItem] = []

        items.append(verifyFilter(expected: expected, hashProvider: hashProvider))
        items.append(verifyPPD(expected: expected, hashProvider: hashProvider))
        if let checkPPDSettings {
            let matches = checkPPDSettings(expected.queueName)
            items.append(PostInstallCheckItem(
                id: "postInstall.ppd.settings", title: "打印配置",
                status: matches.map { $0 ? .passed : .failed } ?? .unableToCheck,
                summary: matches.map { $0 ? "过滤器路径和关键打印默认值正确。" : "关键打印配置与内嵌版本不同。" }
                    ?? "无法读取关键打印设置。",
                details: "检查过滤器路径、型号、默认纸张、分辨率和颜色模式。",
                expected: nil, actual: nil
            ))
        }
        items.append(verifyQueueExistence(expected: expected, runner: runner))
        items.append(verifyDeviceURI(expected: expected, runner: runner))
        items.append(verifyPrinterConnection(configuration.connectionState))
        items.append(verifyQueueEnabled(expected: expected, runner: runner))
        items.append(verifyCUPSStatus(runner: runner))
        items.append(scopeItem(expected: expected))

        return summarize(items: items)
    }

    // MARK: - Expectations

    private static func deriveExpectedState(
        plan: InstallPlan,
        configuration: InstallConfigurationSnapshot
    ) -> ExpectedState {
        let filterAction = plan.actions.first {
            $0.kind == .installFilter
                || $0.kind == .replaceFilter
                || $0.kind == .keepExistingFilter
        }
        let queueAction = plan.actions.first {
            $0.kind == .createQueue || $0.kind == .preserveExistingQueue
        }
        let queueConfiguration = queueAction?.queueConfiguration

        return ExpectedState(
            queueName: queueConfiguration?.queueName ?? configuration.queueName,
            deviceURI: queueConfiguration?.deviceURI ?? configuration.deviceURI,
            filterPath: filterAction?.targetPath
                ?? DriverResourceIntegrity.expectedFilterInstallPath,
            filterHash: filterAction?.expectedSHA256
                ?? DriverResourceIntegrity.expectedFilterSHA256,
            ppdHash: queueConfiguration?.ppdSHA256
                ?? DriverResourceIntegrity.expectedPPDSHA256
        )
    }

    // MARK: - Individual checks

    private static func verifyFilter(
        expected: ExpectedState,
        hashProvider: (URL) -> String?
    ) -> PostInstallCheckItem {
        let id = "postInstall.filter.hash"
        let url = URL(fileURLWithPath: expected.filterPath).standardizedFileURL
        let actual = hashProvider(url)

        guard let actual else {
            return PostInstallCheckItem(
                id: id,
                title: "系统过滤器完整性",
                status: .unableToCheck,
                summary: "无法计算系统过滤器 SHA256，不能确认安装后状态。",
                details: "只读取目标文件摘要，不修改任何系统文件。",
                expected: expected.filterHash,
                actual: "无法读取或计算摘要"
            )
        }

        let matches = DriverResourceIntegrity.isTrustedResourceHash(
            actual,
            expectedHash: expected.filterHash
        )

        return PostInstallCheckItem(
            id: id,
            title: "系统过滤器完整性",
            status: matches ? .passed : .failed,
            summary: matches
                ? "系统过滤器 SHA256 与计划期望一致。"
                : "系统过滤器 SHA256 与计划期望不一致。",
            details: "仅比较文件摘要，不修改系统文件。",
            expected: expected.filterHash,
            actual: actual
        )
    }

    private static func verifyPPD(
        expected: ExpectedState,
        hashProvider: (URL) -> String?
    ) -> PostInstallCheckItem {
        let id = "postInstall.ppd.hash"
        // 只读固定系统位置；不采用计划中的 App PPD 路径。
        let url = CUPSQueueConfigurator.installedPPDURL(queueName: expected.queueName)
        let actual = hashProvider(url)

        guard let actual else {
            return PostInstallCheckItem(
                id: id,
                title: "队列 PPD 摘要",
                status: .unableToCheck,
                summary: "无法计算队列 PPD 摘要。",
                details: "PPD 路径按系统约定只读推导，不使用计划中的 App 路径。",
                expected: expected.ppdHash,
                actual: "无法读取或计算摘要"
            )
        }

        let matches = DriverResourceIntegrity.isTrustedResourceHash(
            actual,
            expectedHash: expected.ppdHash
        )

        // 历史 PPD 差异已知且延期处理：差异本身不等于打印失败，
        // 记录 warning，绝不覆盖正式队列 PPD，也不作为阻断依据。
        return PostInstallCheckItem(
            id: id,
            title: "队列 PPD 摘要",
            status: matches ? .passed : .warning,
            summary: matches
                ? "队列 PPD 摘要与计划期望一致。"
                : "队列 PPD 摘要与计划期望不同，按既有决定仅提示、不覆盖、不阻断。",
            details: "历史差异已知且延期处理；本组件不修改 PPD，也不据此判定安装失败。",
            expected: expected.ppdHash,
            actual: actual
        )
    }

    private static func verifyQueueExistence(
        expected: ExpectedState,
        runner: CUPSCommandRunner
    ) -> PostInstallCheckItem {
        let id = "postInstall.queue.exists"
        let existence = CUPSQueueConfigurator.queueExists(
            expected.queueName,
            runner: runner
        )

        let status: InstallCheckStatus
        let summary: String
        switch existence {
        case .exists:
            status = .passed
            summary = "目标队列存在。"
        case .missing:
            status = .failed
            summary = "目标队列不存在。"
        case .unableToCheck:
            status = .unableToCheck
            summary = "无法可靠确认目标队列是否存在。"
        }

        return PostInstallCheckItem(
            id: id,
            title: "目标打印队列存在性",
            status: status,
            summary: summary,
            details: "只读查询 lpstat -p <队列名>，不创建或修改队列。",
            expected: expected.queueName,
            actual: existence == .exists ? expected.queueName : "未确认存在"
        )
    }

    private static func verifyDeviceURI(
        expected: ExpectedState,
        runner: CUPSCommandRunner
    ) -> PostInstallCheckItem {
        let id = "postInstall.queue.deviceURI"
        let actual: String?

        do {
            let result = try runner(
                CUPSQueueConfigurator.lpstatPath,
                ["-v", expected.queueName]
            )
            guard result.exitCode == 0 else {
                return uriItem(
                    id: id,
                    status: .unableToCheck,
                    summary: "lpstat -v 查询失败，无法读回设备 URI。",
                    expected: expected.deviceURI,
                    actual: "退出码 \(result.exitCode)"
                )
            }
            actual = PrinterDeviceURI.parse(fromLPStat: result.stdout)
        } catch {
            return uriItem(
                id: id,
                status: .unableToCheck,
                summary: "无法执行 lpstat -v，无法读回设备 URI。",
                expected: expected.deviceURI,
                actual: "查询失败"
            )
        }

        guard let actual else {
            return uriItem(
                id: id,
                status: .unableToCheck,
                summary: "lpstat -v 输出中未能解析出设备 URI。",
                expected: expected.deviceURI,
                actual: "无可用 URI"
            )
        }

        let matches = PrinterDeviceURI.matches(actual, expected.deviceURI)

        return uriItem(
            id: id,
            status: matches ? .passed : .failed,
            summary: matches
                ? "队列设备 URI 与配置快照一致。"
                : "队列设备 URI 与配置快照不一致。",
            expected: expected.deviceURI,
            actual: actual
        )
    }

    private static func uriItem(
        id: String,
        status: InstallCheckStatus,
        summary: String,
        expected: String,
        actual: String
    ) -> PostInstallCheckItem {
        PostInstallCheckItem(
            id: id,
            title: "队列设备 URI",
            status: status,
            summary: summary,
            details: "复用 PrinterDeviceURI 解析与匹配规则，只读查询 lpstat -v。",
            expected: expected,
            actual: actual
        )
    }

    private static func verifyPrinterConnection(
        _ connection: PrinterConnectionState?
    ) -> PostInstallCheckItem {
        let confirmed = connection?.identityConfirmation
        return PostInstallCheckItem(
            id: "postInstall.printer.connection",
            title: "打印机实际连接",
            status: confirmed.map { $0 ? .passed : .failed } ?? .unableToCheck,
            summary: connection?.displayMessage ?? "未取得 IPP 连接结果。",
            details: "使用 App 发起的只读 IPP 型号查询结果。",
            expected: "HP Laser 102w",
            actual: nil
        )
    }

    private static func verifyQueueEnabled(
        expected: ExpectedState,
        runner: CUPSCommandRunner
    ) -> PostInstallCheckItem {
        let id = "postInstall.queue.enabled"
        let output: String

        do {
            let result = try runner(
                CUPSQueueConfigurator.lpstatPath,
                ["-p", expected.queueName, "-l"]
            )
            guard result.exitCode == 0 else {
                return enabledItem(
                    id: id,
                    status: .unableToCheck,
                    summary: "无法读取队列启用状态。",
                    expected: expected.queueName,
                    actual: "退出码 \(result.exitCode)"
                )
            }
            output = result.stdout
        } catch {
            return enabledItem(
                id: id,
                status: .unableToCheck,
                summary: "无法执行 lpstat -p -l，无法读取队列启用状态。",
                expected: expected.queueName,
                actual: "查询失败"
            )
        }

        // 与 DriverDiagnostics.checkQueue 相同的多语言启用识别规则。
        let lower = output.lowercased()
        let isDisabled =
            lower.contains("disabled") ||
            output.contains("已停用") ||
            output.contains("已禁用")
        let isEnabled =
            lower.contains("enabled since") ||
            output.contains("启用时间") ||
            output.contains("已启用")

        let status: InstallCheckStatus
        let summary: String
        if isDisabled {
            status = .warning
            summary = "目标队列存在，但当前报告为停用状态。"
        } else if isEnabled {
            status = .passed
            summary = "目标队列存在且报告为启用状态。"
        } else {
            status = .warning
            summary = "目标队列存在，但无法可靠识别其启用状态。"
        }

        return enabledItem(
            id: id,
            status: status,
            summary: summary,
            expected: "\(expected.queueName) 存在且启用",
            actual: output.isEmpty ? "无输出" : output
        )
    }

    private static func enabledItem(
        id: String,
        status: InstallCheckStatus,
        summary: String,
        expected: String,
        actual: String
    ) -> PostInstallCheckItem {
        PostInstallCheckItem(
            id: id,
            title: "队列启用状态",
            status: status,
            summary: summary,
            details: "只读查询 lpstat -p <队列名> -l；识别规则与诊断模块一致。",
            expected: expected,
            actual: actual
        )
    }

    private static func verifyCUPSStatus(
        runner: CUPSCommandRunner
    ) -> PostInstallCheckItem {
        let id = "postInstall.cups.scheduler"
        let result: CUPSCommandResult?

        do {
            result = try runner(CUPSQueueConfigurator.lpstatPath, ["-r"])
        } catch {
            return schedulerItem(
                id: id,
                status: .unableToCheck,
                summary: "无法执行 lpstat -r，不能确认 CUPS 调度服务状态。",
                actual: "命令启动失败"
            )
        }

        guard let result, result.exitCode == 0 else {
            let actual = result.map { "退出码 \($0.exitCode)" } ?? "无结果"
            return schedulerItem(
                id: id,
                status: result == nil ? .unableToCheck : .failed,
                summary: "CUPS 调度服务未返回成功状态。",
                actual: actual
            )
        }

        return schedulerItem(
            id: id,
            status: .passed,
            summary: "CUPS 调度服务能够响应。",
            actual: "lpstat -r 执行成功"
        )
    }

    private static func schedulerItem(
        id: String,
        status: InstallCheckStatus,
        summary: String,
        actual: String
    ) -> PostInstallCheckItem {
        PostInstallCheckItem(
            id: id,
            title: "CUPS 调度服务",
            status: status,
            summary: summary,
            details: "只读查询 lpstat -r，不重启或修改 CUPS 服务。",
            expected: "lpstat -r 返回成功",
            actual: actual
        )
    }

    private static func scopeItem(
        expected: ExpectedState
    ) -> PostInstallCheckItem {
        PostInstallCheckItem(
            id: scopeItemID,
            title: "验证范围说明",
            status: .info,
            summary: "本次仅为只读状态核验，不声称真实打印成功。",
            details: "依据队列、系统文件和 IPP 查询结果。",
            expected: expected.deviceURI,
            actual: "只读核验"
        )
    }

    // MARK: - Verdict

    private static func summarize(
        items: [PostInstallCheckItem]
    ) -> PostInstallVerificationReport {
        let hasDefinitiveFailure = items.contains {
            $0.status == .failed || $0.status == .blocked
        }

        let keyItems = items.filter { keyItemIDs.contains($0.id) }
        let allKeyItemsPassed =
            keyItems.count == keyItemIDs.count &&
            keyItems.allSatisfy {
                $0.status == .passed || $0.status == .info
            }

        let settingsUnknown = items.contains {
            $0.id == "postInstall.ppd.settings" && $0.status == .unableToCheck
        }
        let connectionUnknown = items.contains { $0.id == "postInstall.ppd.settings" }
            && items.contains {
                $0.id == "postInstall.printer.connection" && $0.status == .unableToCheck
            }
        let succeeded = allKeyItemsPassed && !hasDefinitiveFailure && !settingsUnknown && !connectionUnknown
        let canConclude = succeeded || hasDefinitiveFailure
        let overallStatus: InstallCheckStatus = succeeded
            ? .passed
            : (hasDefinitiveFailure ? .failed : .unableToCheck)

        return PostInstallVerificationReport(
            generatedAt: Date(),
            items: items,
            overallStatus: overallStatus,
            succeeded: succeeded,
            canConclude: canConclude
        )
    }
}
