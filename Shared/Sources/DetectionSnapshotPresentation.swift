import Foundation

/// 快照到既有报告模型的纯映射。
///
/// 本类型只做数据投影，不执行命令、不读文件、不计算摘要。阶段 B 的 App 接线
/// 可以直接用这些函数把固定 CLI 返回的快照转换成现有 UI 依赖的报告结构。
enum DetectionSnapshotPresentation {

    // MARK: - Queue discovery

    static func queueDiscoveryReport(
        from snapshot: DetectionSnapshot,
        configuration: InstallConfigurationSnapshot?,
        errorMessage: String? = nil
    ) -> CUPSQueueDiscoveryReport {
        let queues = snapshot.allQueues.map { queue in
            CUPSQueueSnapshot(
                queueName: queue.queueName,
                ownership: ownership(for: queue.ownershipRaw),
                detail: queue.detail,
                deviceURI: queue.deviceURI,
                isEnabled: triStateToBool(queue.enabled),
                isAcceptingRequests: triStateToBool(queue.accepting),
                ppdPath: queue.ppdPath,
                ppdExists: queue.ppdExists,
                ppdReadable: queue.ppdDetails != nil,
                ppdManufacturer: queue.ppdDetails?.manufacturer,
                ppdModelName: queue.ppdDetails?.modelName,
                ppdNickName: queue.ppdDetails?.nickName,
                cupsFilterPaths: queue.ppdDetails?.filterPaths ?? [],
                missingFilterPaths: queue.missingFilterPaths,
                inspectionFailed: queue.exists == .unknown
                    || queue.enabled == .unknown
                    || queue.accepting == .unknown
                    || queue.deviceURI == nil,
                duplicateQueueNames: queue.duplicateQueueNames
            )
        }

        let configuredQueues: [CUPSQueueConfigurationStatus]
        if let configuration {
            let target = snapshot.targetQueue
            let queueExists = target?.exists == .success
            let deviceMatches: Bool? = target?.deviceURI.map { actual in
                PrinterDeviceURI.matches(actual, configuration.deviceURI)
            }

            let issue: String?
            if target?.exists == .unknown || target == nil {
                issue = "无法确认 App 配置的打印队列是否存在。"
            } else if !queueExists {
                issue = "未检测到 App 配置的打印队列。"
            } else if deviceMatches == false {
                issue = "现有队列的设备 URI 与 App 配置不一致；不会自动覆盖。"
            } else {
                issue = nil
            }

            configuredQueues = [
                CUPSQueueConfigurationStatus(
                    queueName: configuration.queueName,
                    displayName: configuration.displayName,
                    expectedDeviceURI: configuration.deviceURI,
                    queueExists: queueExists,
                    deviceURIMatches: deviceMatches,
                    issueDescription: issue
                )
            ]
        } else {
            configuredQueues = []
        }

        return CUPSQueueDiscoveryReport(
            generatedAt: snapshot.generatedAt,
            canEnumerateQueues: snapshot.queueEnumeration == .success,
            queues: queues,
            configuredQueues: configuredQueues,
            errorMessage: errorMessage ?? (snapshot.queueEnumeration != .success
                ? "无法枚举 CUPS 队列，检测结果只反映已知事实。"
                : nil)
        )
    }

    // MARK: - Preflight items

    static func preflightItems(
        from snapshot: DetectionSnapshot,
        configuration: InstallConfigurationSnapshot?
    ) -> [InstallPreflightItem] {
        var items: [InstallPreflightItem] = []

        guard let configuration else {
            items.append(preflightItem(
                "printer.configuration",
                "打印机配置",
                .blocked,
                "缺少有效的打印机配置，无法执行安装预检",
                "预检必须使用 App 中已保存的显示名称、CUPS 队列名称和设备 URI，不再使用固定开发机队列。",
                "App 提供的打印机配置",
                "未提供"
            ))
            return items
        }

        items.append(preflightItem(
            "printer.configuration",
            "打印机配置",
            .passed,
            "已载入 App 中的打印机配置",
            "显示名称：\(configuration.displayName)；队列名称：\(configuration.queueName)；设备 URI：\(configuration.deviceURI)。",
            configuration.deviceURI,
            "配置已提供"
        ))

        let isRoot = snapshot.helperIsRoot == .success
        items.append(preflightItem(
            "helper.root",
            "特权执行身份",
            .info,
            isRoot ? "当前以 root 身份运行" : "只读预检不需要 root 权限",
            isRoot
                ? "后续写入仍会在独立授权请求中以 root 身份重新检测并执行。"
                : "系统级安装、修复和卸载会在后续写入阶段通过 App 请求 macOS 管理员授权，并由固定 CLI 以 root 身份重新检测。只读预检不授予执行权限。",
            "只读预检不要求 root；写入阶段由 macOS 授权",
            isRoot ? "euid=0" : "euid≠0"
        ))

        items.append(preflightItem(
            "resources.location",
            "定位内嵌驱动资源",
            snapshot.driverRootResolved ? .passed : .failed,
            snapshot.driverRootResolved
                ? "已定位 App 内嵌驱动目录"
                : "无法定位 App 内嵌驱动目录",
            "PKG 布局下预期目录为 /Library/Printers/HP-Laser-102w/Drivers/HP-Laser-102w；开发模式可回退到 App.app/Contents/Resources/Drivers/HP-Laser-102w。",
            "/Library/Printers/HP-Laser-102w/Drivers/HP-Laser-102w 或 App.app/Contents/Resources/Drivers/HP-Laser-102w",
            snapshot.driverRootResolved ? "定位成功" : "无法定位"
        ))

        let manifestValid = snapshot.manifestValid == .success
        items.append(preflightItem(
            "manifest.identity",
            "驱动清单结构与产品身份",
            manifestValid ? .passed : .failed,
            manifestValid
                ? "驱动清单字段与首发产品配置一致"
                : "驱动清单字段不符合首发产品预期",
            snapshot.manifestErrors.isEmpty
                ? "已通过共享模块校验 Manifest 结构、产品身份、资源路径及编译期可信 SHA256。"
                : "校验失败：" + snapshot.manifestErrors.joined(separator: "；"),
            "HP Laser 102w / arm64 / 固定资源路径",
            manifestValid ? "匹配" : "存在不匹配字段"
        ))

        let versionOK = snapshot.meetsMinimumMacOS == .success
        items.append(preflightItem(
            "system.macos",
            "macOS 版本",
            versionOK ? .passed : .blocked,
            versionOK
                ? "当前系统满足最低版本要求"
                : "当前系统低于驱动要求的最低版本",
            "最低系统版本使用 App 与固定 CLI 共享的编译期可信产品配置。",
            "macOS \(DriverResourceIntegrity.expectedMinimumMacOSVersion) 或更高",
            snapshot.macOSVersion
        ))

        appendFilterPreflightItem(
            snapshot.embeddedFilter,
            id: "embedded.filter",
            title: "内嵌打印过滤器",
            into: &items
        )
        appendFileTypePreflightItem(
            snapshot.embeddedFilter,
            id: "embedded.filter.architecture",
            title: "内嵌过滤器架构",
            into: &items
        )
        appendFilterPreflightItem(
            snapshot.embeddedPPD,
            id: "embedded.ppd",
            title: "内嵌 PPD 文件",
            into: &items
        )

        let directoryPassed = snapshot.targetDirectoryStatus == .success
        items.append(preflightItem(
            "target.directory",
            "过滤器安装目录",
            directoryPassed ? .passed : .blocked,
            directoryPassed
                ? "安装目录存在且未发现符号链接"
                : "安装目录不满足安全要求",
            snapshot.targetDirectoryDetail,
            DriverResourceIntegrity.expectedFilterInstallPath + "（真实目录，无符号链接）",
            snapshot.targetDirectoryDetail
        ))

        let target = snapshot.systemFilter
        let targetStatus: InstallCheckStatus = target.exists
            ? (target.matches == .success ? .passed
                : (target.matches == .unknown ? .unableToCheck : .warning))
            : .passed
        items.append(preflightItem(
            "target.filter",
            "现有系统过滤器",
            targetStatus,
            target.exists
                ? (target.matches == .success
                    ? "现有过滤器与当前内嵌版本一致"
                    : "现有过滤器与当前内嵌版本不同")
                : "系统安装位置尚无目标过滤器",
            "仅比较文件摘要，不修改系统文件。",
            target.expectedSHA256,
            target.sha256 ?? "文件不存在"
        ))

        let cupsOK = snapshot.scheduler == .success
        items.append(preflightItem(
            "cups.scheduler",
            "CUPS 调度服务",
            cupsOK ? .passed : .failed,
            cupsOK
                ? "CUPS 调度服务能够响应"
                : "无法确认 CUPS 调度服务正常运行",
            snapshot.schedulerDetail.isEmpty ? "无法启动 /usr/bin/lpstat。" : snapshot.schedulerDetail,
            "lpstat -r 返回成功",
            "状态未知"
        ))

        let queue = snapshot.targetQueue
        let queueStatusValue: InstallCheckStatus = queue.map { queueStatusForPreflight($0) }
            ?? .unableToCheck
        let queueSummaryValue = queue.map(queueSummary) ?? "无法可靠判断目标队列是否存在"
        items.append(preflightItem(
            "cups.queue",
            "目标打印队列",
            queueStatusValue,
            queueSummaryValue,
            "通过一次只读检测同时判断目标队列存在性与启用状态，并读取其设备 URI 与 App 配置对照。",
            "\(configuration.queueName) · \(configuration.deviceURI)",
            queue.map { $0.exists == .success ? "已存在" : "不存在" } ?? "状态未知"
        ))

        return items
    }

    static func overallPreflightStatus(
        from items: [InstallPreflightItem]
    ) -> InstallCheckStatus {
        if items.contains(where: { $0.status == .blocked }) {
            return .blocked
        }
        if items.contains(where: { $0.status == .failed }) {
            return .failed
        }
        if items.contains(where: {
            $0.status == .warning || $0.status == .unableToCheck
        }) {
            return .warning
        }
        return .passed
    }

    // MARK: - Private mapping helpers

    private static func ownership(for rawValue: String) -> CUPSQueueOwnership {
        CUPSQueueOwnership(rawValue: rawValue) ?? .unmanaged
    }

    private static func triStateToBool(_ state: DetectionTriState) -> Bool? {
        switch state {
        case .success: return true
        case .failure: return false
        case .unknown: return nil
        }
    }

    private static func queueStatusForPreflight(
        _ queue: QueueDetection
    ) -> InstallCheckStatus {
        switch queue.exists {
        case .unknown: return .unableToCheck
        case .failure: return .passed
        case .success:
            switch queue.enabled {
            case .success: return .info
            case .failure, .unknown: return .unableToCheck
            }
        }
    }

    private static func queueSummary(_ queue: QueueDetection) -> String {
        switch queue.exists {
        case .unknown:
            return "无法可靠判断目标队列是否存在"
        case .failure:
            return "未检测到 App 配置的打印队列 \(queue.queueName)"
        case .success:
            switch queue.enabled {
            case .success: return "目标队列存在且报告为启用状态"
            case .failure: return "目标队列存在，但当前处于停用状态"
            case .unknown: return "目标队列存在，但无法可靠识别其启用状态"
            }
        }
    }

    private static func appendFilterPreflightItem(
        _ resource: ResourceInspection,
        id: String,
        title: String,
        into items: inout [InstallPreflightItem]
    ) {
        let valid = resource.matches == .success
        items.append(preflightItem(
            id,
            title,
            valid ? .passed : .failed,
            valid ? "存在且 SHA256 匹配" : "缺失、类型异常或 SHA256 不匹配",
            "检查普通文件属性并计算文件 SHA256。",
            resource.expectedSHA256,
            resource.sha256 ?? "无法读取或计算"
        ))
    }

    private static func appendFileTypePreflightItem(
        _ resource: ResourceInspection,
        id: String,
        title: String,
        into items: inout [InstallPreflightItem]
    ) {
        let ok = resource.fileType?.contains("arm64") == true &&
            resource.fileType?.contains("Mach-O") == true
        items.append(preflightItem(
            id,
            title,
            ok ? .passed : .failed,
            ok ? "过滤器为 Mach-O arm64" : "无法确认过滤器为 Mach-O arm64",
            resource.fileType ?? "无法读取文件类型。",
            "Mach-O arm64",
            resource.fileType ?? "未知"
        ))
    }

    private static func preflightItem(
        _ id: String,
        _ title: String,
        _ status: InstallCheckStatus,
        _ summary: String,
        _ details: String,
        _ expected: String?,
        _ actual: String?
    ) -> InstallPreflightItem {
        InstallPreflightItem(
            id: id,
            title: title,
            status: status,
            summary: summary,
            details: details,
            expected: expected,
            actual: actual
        )
    }
}
