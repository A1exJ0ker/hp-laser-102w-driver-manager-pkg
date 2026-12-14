import Foundation
import Darwin

// MARK: - Preflight engine

enum DriverInstallPreflight {

    enum QueuePresence {
        case exists
        case missing
        case unableToCheck
    }

    /// 唯一读事实入口：所有系统事实来自传入快照，不再重复执行命令或哈希。
    /// 阻断项、canProceed 语义、安装计划生成与登记链保持原样。
    static func run(
        configuration: InstallConfigurationSnapshot?,
        snapshot: DetectionSnapshot
    ) -> InstallPreflightReport {
        var items: [InstallPreflightItem] = []

        // 0. 用户打印机配置
        guard let configuration else {
            add(
                &items,
                id: "printer.configuration",
                title: "打印机配置",
                status: .blocked,
                summary: "缺少有效的打印机配置，无法执行安装预检",
                details: "预检必须使用 App 中已保存的显示名称、CUPS 队列名称和设备 URI，不再使用固定开发机队列。",
                expected: "App 提供的打印机配置",
                actual: "未提供"
            )

            return makeReport(items: items, plan: nil)
        }

        let queueName: String

        do {
            queueName = try PrinterConfiguration.validatedQueueName(
                configuration.queueName
            )
        } catch {
            add(
                &items,
                id: "printer.configuration",
                title: "打印机配置",
                status: .blocked,
                summary: "打印机队列名称不符合 CUPS 命名要求",
                details: error.localizedDescription,
                expected: "合法的 CUPS 队列名称",
                actual: configuration.queueName
            )

            return makeReport(items: items, plan: nil)
        }

        guard (try? ManualPrinterEndpoint.fromAdvancedURI(
            configuration.deviceURI
        )) != nil else {
            add(
                &items,
                id: "printer.configuration",
                title: "打印机配置",
                status: .blocked,
                summary: "打印机设备 URI 无效",
                details: "设备 URI 必须是可解析的 ipp:// 或 ipps:// 地址。",
                expected: "ipp:// 或 ipps:// 设备 URI",
                actual: configuration.deviceURI
            )

            return makeReport(items: items, plan: nil)
        }

        add(
            &items,
            id: "printer.configuration",
            title: "打印机配置",
            status: .passed,
            summary: "已载入 App 中的打印机配置",
            details: "显示名称：\(configuration.displayName)；队列名称：\(queueName)；设备 URI：\(configuration.deviceURI)。",
            expected: configuration.deviceURI,
            actual: "配置已提供"
        )

        let connection = snapshot.printerConnection
        add(
            &items,
            id: "printer.connection",
            title: "打印机连接与型号",
            status: connection?.identityConfirmation == true ? .passed : .blocked,
            summary: connection?.displayMessage ?? "尚未检测打印机连接",
            details: connection?.guidance ?? "通过 IPP 查询核对目标型号。",
            expected: "HP Laser 102w",
            actual: nil
        )

        // 连接确认是生成写入计划的前置事实，不能只作为展示项。
        // 缺少确认时必须在授权前终止，否则 apply-install 会在 root
        // 身份下重新检测并失败。
        guard connection?.identityConfirmation == true else {
            return makeReport(items: items, plan: nil)
        }

        // 1. 固定 CLI 权限
        let isRoot = snapshot.helperIsRoot == .success

        add(
            &items,
            id: "helper.root",
            title: "特权执行身份",
            status: .info,
            summary: isRoot
                ? "当前以 root 身份运行"
                : "只读预检不需要 root 权限",
            details: isRoot
                ? "后续写入仍会在独立授权请求中以 root 身份重新检测并执行。"
                : "系统级安装、修复和卸载会在后续写入阶段通过 App 请求 macOS 管理员授权，并由固定 CLI 以 root 身份重新检测。只读预检不授予执行权限。",
            expected: "只读预检不要求 root；写入阶段由 macOS 授权",
            actual: isRoot ? "euid=0" : "euid≠0"
        )

        // 2. App 内嵌资源定位
        guard snapshot.driverRootResolved else {
            add(
                &items,
                id: "resources.location",
                title: "定位内嵌驱动资源",
                status: .failed,
                summary: "无法定位 App 内嵌驱动目录",
                details: "PKG 布局下预期目录为 /Library/Printers/HP-Laser-102w/Drivers/HP-Laser-102w；开发模式可回退到 App.app/Contents/Resources/Drivers/HP-Laser-102w。",
                expected: "App 内嵌驱动资源目录",
                actual: "无法定位"
            )

            return makeReport(items: items, plan: nil)
        }

        let driverRoot = URL(
            fileURLWithPath: snapshot.embeddedPPD.path
        )
        .deletingLastPathComponent()
        .deletingLastPathComponent()

        add(
            &items,
            id: "resources.location",
            title: "定位内嵌驱动资源",
            status: .passed,
            summary: "已定位 App 内嵌驱动目录",
            details: driverRoot.path,
            expected: "/Library/Printers/HP-Laser-102w/Drivers/HP-Laser-102w 或 App.app/Contents/Resources/Drivers/HP-Laser-102w",
            actual: "定位成功"
        )

        // 3. Manifest 结构与产品身份
        guard snapshot.manifestValid == .success else {
            add(
                &items,
                id: "manifest.decode",
                title: "驱动清单",
                status: .failed,
                summary: "manifest.json 缺失或结构不符合预期",
                details: "无法解码驱动清单，停止生成安装计划。",
                expected: "schema_version=1 的驱动清单",
                actual: "读取或解码失败"
            )

            if snapshot.manifestValid == .failure {
                add(
                    &items,
                    id: "manifest.identity",
                    title: "驱动清单结构与产品身份",
                    status: .failed,
                    summary: "驱动清单字段不符合首发产品预期",
                    details: "校验失败：" + snapshot.manifestErrors.joined(separator: "；"),
                    expected: "HP Laser 102w / arm64 / 固定资源路径",
                    actual: "存在不匹配字段"
                )
            }

            return makeReport(items: items, plan: nil)
        }

        let manifestValidationErrors = snapshot.manifestErrors
        let manifestValid = manifestValidationErrors.isEmpty

        add(
            &items,
            id: "manifest.identity",
            title: "驱动清单结构与产品身份",
            status: manifestValid ? .passed : .failed,
            summary: manifestValid
                ? "驱动清单字段与首发产品配置一致"
                : "驱动清单字段不符合首发产品预期",
            details: manifestValidationErrors.isEmpty
                ? "已通过共享模块校验 Manifest 结构、产品身份、资源路径及编译期可信 SHA256。"
                : "校验失败：" + manifestValidationErrors.joined(separator: "；"),
            expected: "HP Laser 102w / arm64 / 固定资源路径",
            actual: manifestValid ? "匹配" : "存在不匹配字段"
        )

        guard manifestValid else {
            return makeReport(items: items, plan: nil)
        }

        // 4. 系统版本
        let minimumVersion = DriverResourceIntegrity.expectedMinimumMacOSVersion
        let versionOK = snapshot.meetsMinimumMacOS == .success

        add(
            &items,
            id: "system.macos",
            title: "macOS 版本",
            status: versionOK ? .passed : .blocked,
            summary: versionOK
                ? "当前系统满足最低版本要求"
                : "当前系统低于驱动要求的最低版本",
            details: "最低系统版本使用 App 与固定 CLI 共享的编译期可信产品配置。",
            expected: "macOS \(minimumVersion) 或更高",
            actual: snapshot.macOSVersion
        )

        // 5. 内嵌过滤器文件
        let embeddedFilter = snapshot.embeddedFilter
        let embeddedFilterValid = embeddedFilter.matches == .success

        add(
            &items,
            id: "embedded.filter",
            title: "内嵌打印过滤器",
            status: embeddedFilterValid ? .passed : .failed,
            summary: embeddedFilterValid
                ? "内嵌过滤器存在且 SHA256 匹配"
                : "内嵌过滤器缺失、类型异常或 SHA256 不匹配",
            details: "检查普通文件属性并计算文件 SHA256。",
            expected: DriverResourceIntegrity.expectedFilterSHA256,
            actual: embeddedFilter.sha256 ?? "无法读取或计算"
        )

        let architecture = embeddedFilter.fileType
        let architectureOK =
            architecture?.contains("arm64") == true &&
            architecture?.contains("Mach-O") == true

        add(
            &items,
            id: "embedded.filter.architecture",
            title: "内嵌过滤器架构",
            status: architectureOK ? .passed : .failed,
            summary: architectureOK
                ? "过滤器为 Mach-O arm64"
                : "无法确认过滤器为 Mach-O arm64",
            details: architecture ?? "无法读取文件类型。",
            expected: "Mach-O arm64",
            actual: architecture ?? "未知"
        )

        // 6. 内嵌 PPD
        let embeddedPPD = snapshot.embeddedPPD
        let embeddedPPDValid = embeddedPPD.matches == .success

        add(
            &items,
            id: "embedded.ppd",
            title: "内嵌 PPD 文件",
            status: embeddedPPDValid ? .passed : .failed,
            summary: embeddedPPDValid
                ? "内嵌 PPD 存在且 SHA256 匹配"
                : "内嵌 PPD 缺失、类型异常或 SHA256 不匹配",
            details: "PPD 将在后续创建 CUPS 队列时使用，本阶段不会安装或覆盖系统 PPD。",
            expected: DriverResourceIntegrity.expectedPPDSHA256,
            actual: embeddedPPD.sha256 ?? "无法读取或计算"
        )

        // 7. 目标目录安全检查
        let targetURL = URL(fileURLWithPath: DriverResourceIntegrity.expectedFilterInstallPath)
        let parentURL = targetURL.deletingLastPathComponent()
        let targetDirectoryStatus: InstallCheckStatus =
            snapshot.targetDirectoryStatus == .success ? .passed :
            (snapshot.targetDirectoryStatus == .unknown ? .unableToCheck : .blocked)

        add(
            &items,
            id: "target.directory",
            title: "过滤器安装目录",
            status: targetDirectoryStatus,
            summary: targetDirectoryStatus == .passed
                ? "系统安装目录检查通过"
                : "安装目录不满足安全要求",
            details: snapshot.targetDirectoryDetail,
            expected: parentURL.path + "（真实目录，无符号链接）",
            actual: snapshot.targetDirectoryDetail
        )

        // 8. 目标文件状态
        let targetCheck = existingTargetCheck(
            from: snapshot.systemFilter,
            identity: snapshot.systemFilterIdentity
        )

        let bundledVersion = snapshot.bundledDriverVersion ?? "版本未标注"
        let installedVersion: String
        switch targetCheck.kind {
        case .identical:
            installedVersion = "与内嵌过滤器一致"
        case .missing:
            installedVersion = "未安装"
        case .different, .blocked:
            installedVersion = "版本未确认"
        }
        add(
            &items,
            id: "driver.version",
            title: "驱动版本",
            status: .info,
            summary: "内嵌 \(bundledVersion) · 系统过滤器\(installedVersion)",
            details: "使用过滤器摘要确认是否与内嵌资源一致。"
        )

        add(
            &items,
            id: "target.filter",
            title: "现有系统过滤器",
            status: targetCheck.status,
            summary: targetCheck.summary,
            details: targetCheck.details,
            expected: DriverResourceIntegrity.expectedFilterSHA256,
            actual: targetCheck.hash ?? targetCheck.actual
        )

        // 9. CUPS 服务状态
        let cupsOK = snapshot.scheduler == .success

        add(
            &items,
            id: "cups.scheduler",
            title: "CUPS 调度服务",
            status: cupsOK ? .passed : .failed,
            summary: cupsOK
                ? "CUPS 调度服务能够响应"
                : "无法确认 CUPS 调度服务正常运行",
            details: snapshot.schedulerDetail.isEmpty
                ? "无法启动 /usr/bin/lpstat。"
                : snapshot.schedulerDetail,
            expected: "lpstat -r 返回成功",
            actual: cupsOK ? "exit=0" : "状态未知"
        )

        // 10. 目标队列是否存在，并与用户配置对照
        let queuePresence: QueuePresence
        switch snapshot.targetQueue?.exists {
        case .success: queuePresence = .exists
        case .failure: queuePresence = .missing
        case .unknown, nil: queuePresence = .unableToCheck
        }

        let queueExists = queuePresence == .exists
        let queueDeviceURI = queueExists
            ? snapshot.targetQueue?.deviceURI
            : nil
        let queueDeviceURIMatches: Bool?

        let queueCheckStatus: InstallCheckStatus
        let queueSummary: String
        let queueActual: String

        switch queuePresence {
        case .exists:
            if let queueDeviceURI {
                let matches = PrinterDeviceURI.matches(
                    queueDeviceURI,
                    configuration.deviceURI
                )
                queueDeviceURIMatches = matches
                queueCheckStatus = matches ? .info : .warning
                queueSummary = matches
                    ? "检测到目标队列，设备 URI 与 App 配置一致；安装计划将保留该队列"
                    : "目标队列存在，但设备 URI 与 App 配置不一致；不会自动覆盖"
                queueActual = matches
                    ? "已存在，设备 URI 一致"
                    : "已存在，设备 URI 不一致"
            } else {
                queueDeviceURIMatches = nil
                queueCheckStatus = .unableToCheck
                queueSummary = "目标队列存在，但无法读取其设备 URI"
                queueActual = "已存在，设备 URI 状态未知"
            }

        case .missing:
            queueDeviceURIMatches = nil
            queueCheckStatus = .passed
            queueSummary = "未检测到目标队列；后续队列配置模块将处理创建"
            queueActual = "不存在"

        case .unableToCheck:
            queueDeviceURIMatches = nil
            queueCheckStatus = .unableToCheck
            queueSummary = "无法可靠判断目标队列是否存在"
            queueActual = "状态未知"
        }

        add(
            &items,
            id: "cups.queue",
            title: "目标打印队列",
            status: queueCheckStatus,
            summary: queueSummary,
            details: "通过精确查询 lpstat -p \(queueName) -l 判断目标队列，并读取其设备 URI 与 App 配置对照。只有查询成功且返回队列信息才判定存在；只有识别到明确的队列名称无效错误才判定不存在，其他错误均视为无法判断。",
            expected: "\(queueName) · \(configuration.deviceURI)",
            actual: queueActual
        )

        // 11. 判断能否生成安装计划：与快照的 canProducePlan 判定一致。
        if targetCheck.kind == .different {
            let affectedQueues = upgradeBlockers(in: snapshot, targetQueue: queueName)
            let blocked = !canPlanUpgrade(in: snapshot, configuration: configuration)
            add(
                &items,
                id: "driver.upgrade.impact",
                title: "过滤器升级影响",
                status: blocked ? .blocked : .info,
                summary: blocked ? "无法确认替换过滤器的影响范围" : "已检查现有打印队列",
                details: "替换共享过滤器前，需确认现有文件身份以及其他队列是否依赖它。",
                actual: affectedQueues.isEmpty ? nil : affectedQueues.joined(separator: "、")
            )
            if blocked {
                return makeReport(items: items, plan: nil)
            }
            let ppdPath = driverRoot.appendingPathComponent(DriverResourceIntegrity.expectedPPDPath).path
            do {
                try CUPSQueueConfigurator.verifyInstalledPPDConfiguration(
                    queueName: queueName, expectedPath: ppdPath
                )
            } catch {
                add(
                    &items,
                    id: "driver.upgrade.queuePPD",
                    title: "升级后的队列兼容性",
                    status: .blocked,
                    summary: "无法确认现有队列与新驱动兼容",
                    details: "现有队列的 PPD 缺失、无法读取或关键设置与内嵌 PPD 不一致。"
                )
                return makeReport(items: items, plan: nil)
            }
        }
        let canProceed = snapshot.canProducePlan

        guard canProceed else {
            return makeReport(items: items, plan: nil)
        }

        if targetCheck.kind == .missing {
            let filterPath = DriverResourceIntegrity.expectedFilterInstallPath
            let dependentQueues = snapshot.allQueues.filter {
                $0.ppdDetails?.filterPaths.contains(filterPath) == true
            }.map(\.queueName).sorted()
            if !dependentQueues.isEmpty {
                add(
                    &items,
                    id: "driver.filter.dependents",
                    title: "共享过滤器影响",
                    status: .info,
                    summary: "已有打印队列依赖此过滤器",
                    details: "安装过滤器也会让以下队列重新使用该文件。",
                    actual: dependentQueues.joined(separator: "、")
                )
            }
            if queueExists {
                let ppdPath = driverRoot.appendingPathComponent(DriverResourceIntegrity.expectedPPDPath).path
                do {
                    try CUPSQueueConfigurator.verifyInstalledPPDConfiguration(
                        queueName: queueName, expectedPath: ppdPath
                    )
                } catch {
                    add(
                        &items,
                        id: "driver.repair.queuePPD",
                        title: "现有队列设置",
                        status: .blocked,
                        summary: "无法确认此队列可通过恢复过滤器修复",
                        details: "队列的 PPD 缺失、无法读取或关键设置不匹配。请先检查队列设置。"
                    )
                    return makeReport(items: items, plan: nil)
                }
            }
        }

        // 12. 生成固定 CLI 持有的计划
        var actions: [InstallAction] = []

        switch targetCheck.kind {
        case .missing:
            actions.append(
                InstallAction(
                    id: "filter.install",
                    kind: .installFilter,
                    title: "安装打印过滤器",
                    details: "将内嵌 arm64 过滤器安装到固定系统路径。固定 CLI 会按需创建缺失的系统目录。",
                    targetPath: DriverResourceIntegrity.expectedFilterInstallPath,
                    expectedSHA256: DriverResourceIntegrity.expectedFilterSHA256,
                    existingSHA256: nil,
                    requiresBackup: false
                )
            )

        case .identical:
            actions.append(
                InstallAction(
                    id: "filter.keep",
                    kind: .keepExistingFilter,
                    title: "保留现有打印过滤器",
                    details: "系统文件与内嵌版本 SHA256 一致，无需替换。",
                    targetPath: DriverResourceIntegrity.expectedFilterInstallPath,
                    expectedSHA256: DriverResourceIntegrity.expectedFilterSHA256,
                    existingSHA256: targetCheck.hash,
                    requiresBackup: false,
                    existingFileIdentity: targetCheck.identity
                )
            )

        case .different:
            actions.append(
                InstallAction(
                    id: "filter.replace",
                    kind: .replaceFilter,
                    title: "备份并替换现有打印过滤器",
                    details: "现有文件与内嵌版本不同。执行前必须备份原文件。",
                    targetPath: DriverResourceIntegrity.expectedFilterInstallPath,
                    expectedSHA256: DriverResourceIntegrity.expectedFilterSHA256,
                    existingSHA256: targetCheck.hash,
                    requiresBackup: true,
                    existingFileIdentity: targetCheck.identity
                )
            )

        case .blocked:
            break
        }

        let queueConfiguration = InstallQueueConfiguration(
            queueName: queueName,
            deviceURI: configuration.deviceURI,
            displayName: configuration.displayName,
            ppdSourcePath: driverRoot
                .appendingPathComponent(DriverResourceIntegrity.expectedPPDPath)
                .path,
            ppdSHA256: DriverResourceIntegrity.expectedPPDSHA256,
            cupsFilterPath: DriverResourceIntegrity.expectedFilterInstallPath
        )

        if queueExists {
            actions.append(
                InstallAction(
                    id: "queue.preserve",
                    kind: .preserveExistingQueue,
                    title: "保留现有 CUPS 队列",
                    details: queueDeviceURIMatches == true
                        ? "目标队列 \(queueName) 的设备 URI 与 App 配置一致。预检查不会删除、重建或覆盖现有队列及其 PPD。"
                        : "目标队列 \(queueName) 将被保留。安装不会自动覆盖其现有设备 URI 或 PPD。",
                    targetPath: nil,
                    expectedSHA256: nil,
                    existingSHA256: nil,
                    requiresBackup: false,
                    queueConfiguration: queueConfiguration
                )
            )

            if queueDeviceURIMatches == false {
                actions.append(
                    InstallAction(
                        id: "queue.configuration.review",
                        kind: .manualReview,
                        title: "人工确认现有队列配置",
                        details: "现有队列的设备 URI 与 App 配置不一致。本工具不会自动覆盖该队列；执行真实安装前必须由用户确认如何处理。",
                        targetPath: nil,
                        expectedSHA256: nil,
                        existingSHA256: nil,
                        requiresBackup: false,
                        queueConfiguration: queueConfiguration
                    )
                )
            }
        } else if queuePresence == .missing {
            actions.append(
                InstallAction(
                    id: "queue.create",
                    kind: .createQueue,
                    title: "创建 CUPS 打印队列",
                    details: "执行计划时，将使用 App 内嵌 PPD 创建队列 \(queueName)，关联设备 URI 和系统过滤器，并设置显示名称。",
                    targetPath: nil,
                    expectedSHA256: nil,
                    existingSHA256: nil,
                    requiresBackup: false,
                    queueConfiguration: queueConfiguration
                )
            )
        }

        let queueNeedsCreation = queuePresence == .missing

        let risk: InstallRiskLevel =
            targetCheck.kind == .different
                || queueNeedsCreation
                || queueDeviceURIMatches == false
                ? .moderate
                : .low

        let now = snapshot.generatedAt

        let plan = InstallPlan(
            id: UUID(),
            driverID: snapshot.driverID,
            driverName: snapshot.driverName,
            createdAt: now,
            expiresAt: now.addingTimeInterval(10 * 60),
            riskLevel: risk,
            summary: [
                targetCheck.kind == .different
                    ? "需要备份并替换现有过滤器"
                    : targetCheck.kind == .missing
                        ? "可以安装驱动过滤器"
                        : "过滤器已存在且版本一致",
                queueNeedsCreation ? "将创建目标打印队列" : nil,
                queueDeviceURIMatches == false
                    ? "需要人工确认现有队列配置"
                    : nil
            ]
            .compactMap { $0 }
            .joined(separator: "；"),
            actions: actions,
            printerConfiguration: configuration
        )

        do {
            try InstallPlanRegistry.shared.store(plan)
        } catch {
            add(
                &items,
                id: "install.plan.registry",
                title: "登记安装计划",
                status: .blocked,
                summary: "无法登记安装计划，不能继续安装。",
                details: "固定 CLI 的安装计划登记器拒绝了新计划：\(error)。请稍后重新运行安装前预检查。"
            )

            return makeReport(items: items, plan: nil)
        }

        return makeReport(items: items, plan: plan)
    }

    // MARK: - Report

    static func canPlanUpgrade(in snapshot: DetectionSnapshot, configuration: InstallConfigurationSnapshot) -> Bool {
        guard snapshot.canProducePlan,
              snapshot.queueEnumeration == .success,
              snapshot.systemFilterIdentity != nil,
              let queue = snapshot.targetQueue,
              queue.queueName == configuration.queueName,
              queue.exists == .success,
              queue.ownershipRaw == CUPSQueueOwnership.appManaged.rawValue,
              let uri = queue.deviceURI,
              PrinterDeviceURI.matches(uri, configuration.deviceURI) else {
            return false
        }
        return upgradeBlockers(in: snapshot, targetQueue: configuration.queueName).isEmpty
    }

    private static func upgradeBlockers(in snapshot: DetectionSnapshot, targetQueue: String) -> [String] {
        snapshot.allQueues.filter {
            let usesFilter = $0.ppdDetails?.filterPaths.contains(
                DriverResourceIntegrity.expectedFilterInstallPath
            ) == true
            if $0.ppdDetails == nil { return true }
            return usesFilter && ($0.queueName != targetQueue
                || $0.ownershipRaw != CUPSQueueOwnership.appManaged.rawValue)
        }.map(\.queueName)
    }

    private static func makeReport(
        items: [InstallPreflightItem],
        plan: InstallPlan?
    ) -> InstallPreflightReport {
        let overall: InstallCheckStatus

        if items.contains(where: { $0.status == .blocked }) {
            overall = .blocked
        } else if items.contains(where: { $0.status == .failed }) {
            overall = .failed
        } else if items.contains(where: {
            $0.status == .warning || $0.status == .unableToCheck
        }) {
            overall = .warning
        } else {
            overall = .passed
        }

        let canProceed = plan != nil

        return InstallPreflightReport(
            generatedAt: Date(),
            overallStatus: overall,
            canProceed: canProceed,
            items: items,
            plan: plan
        )
    }

    private static func add(
        _ items: inout [InstallPreflightItem],
        id: String,
        title: String,
        status: InstallCheckStatus,
        summary: String,
        details: String,
        expected: String? = nil,
        actual: String? = nil
    ) {
        items.append(
            InstallPreflightItem(
                id: id,
                title: title,
                status: status,
                summary: summary,
                details: details,
                expected: expected,
                actual: actual
            )
        )
    }

    // MARK: - Snapshot fact adapters

    private enum ExistingTargetKind {
        case missing
        case identical
        case different
        case blocked
    }

    private struct ExistingTargetCheck {
        let kind: ExistingTargetKind
        let status: InstallCheckStatus
        let summary: String
        let details: String
        let actual: String
        let hash: String?
        let identity: InstallTargetFileIdentity?
    }

    private static func existingTargetCheck(
        from resource: ResourceInspection,
        identity: InstallTargetFileIdentity?
    ) -> ExistingTargetCheck {
        guard resource.exists else {
            return ExistingTargetCheck(
                kind: .missing,
                status: .passed,
                summary: "系统安装位置尚无目标过滤器",
                details: "后续安装将创建该固定路径的过滤器文件。",
                actual: "文件不存在",
                hash: nil,
                identity: nil
            )
        }

        guard resource.isRegularFileWithoutSymlink else {
            return ExistingTargetCheck(
                kind: .blocked,
                status: .blocked,
                summary: "目标路径不是符合安全要求的普通文件",
                details: "拒绝覆盖符号链接、目录或其他特殊文件。",
                actual: "文件类型不符合要求",
                hash: nil,
                identity: nil
            )
        }

        guard let hash = resource.sha256 else {
            return ExistingTargetCheck(
                kind: .blocked,
                status: .unableToCheck,
                summary: "无法读取现有过滤器或计算 SHA256",
                details: "无法安全判断现有文件版本。",
                actual: "Hash 计算失败",
                hash: nil,
                identity: nil
            )
        }

        if hash == resource.expectedSHA256 {
            return ExistingTargetCheck(
                kind: .identical,
                status: .passed,
                summary: "现有过滤器与当前内嵌版本一致",
                details: "无需替换现有文件。",
                actual: hash,
                hash: hash,
                identity: identity
            )
        }

        return ExistingTargetCheck(
            kind: .different,
            status: .warning,
            summary: "现有过滤器与当前内嵌版本不同",
            details: "后续若替换，必须先备份现有文件。",
            actual: hash,
            hash: hash,
            identity: identity
        )
    }

    /// 供检测服务复用的目录链检查。所有判定保留原有保守语义。
    static func inspectTargetDirectory(
        _ directory: URL
    ) -> (
        status: InstallCheckStatus,
        summary: String,
        details: String,
        actual: String
    ) {
        let normalized = directory.standardizedFileURL

        guard normalized.path.hasPrefix("/") else {
            return (
                .blocked,
                "安装目录不是绝对路径",
                "系统安装路径必须是固定的绝对路径。",
                normalized.path
            )
        }

        let components = normalized.pathComponents
        var current = URL(fileURLWithPath: "/")

        guard case .directory = inspectPathObject(current) else {
            return (
                .unableToCheck,
                "无法检查根目录",
                "无法确认文件系统根目录的类型。",
                "/"
            )
        }

        for component in components.dropFirst() {
            current.appendPathComponent(component)

            switch inspectPathObject(current) {
            case .directory:
                var info = stat()
                guard Darwin.lstat(current.path, &info) == 0,
                      (info.st_mode & S_IFMT) == S_IFDIR,
                      info.st_uid == 0, (info.st_mode & 0o022) == 0 else {
                    return (.blocked, "目录归属或权限不符合要求",
                            "现有父目录必须由 root 所有，且仅允许所有者写入。", current.path)
                }
                continue

            case .symbolicLink:
                return (
                    .blocked,
                    "安装路径包含符号链接",
                    "为避免路径重定向，拒绝在该路径执行安装。",
                    current.path + " 是符号链接"
                )

            case .missing:
                return (
                    .passed,
                    "首次安装需要准备目录",
                    "执行时由固定 CLI 从已验证的父目录开始创建缺失目录。",
                    current.path + " 不存在"
                )

            case .regularFile, .other:
                return (
                    .blocked,
                    "安装路径包含非目录对象",
                    "目标目录链中的现有路径必须均为真实目录。",
                    current.path
                )

            case .unableToCheck(let errorCode):
                return (
                    .unableToCheck,
                    "无法检查安装目录属性",
                    "lstat 检查失败，errno=\(errorCode)。",
                    current.path
                )
            }
        }

        return (
            .passed,
            "安装目录存在且未发现符号链接",
            "已使用 lstat 检查目标目录的全部路径组件。",
            normalized.path
        )
    }

    private enum PathObject {
        case regularFile
        case directory
        case symbolicLink
        case other
        case missing
        case unableToCheck(Int32)
    }

    private static func inspectPathObject(_ url: URL) -> PathObject {
        var info = stat()

        let result = url.path.withCString { path in
            Darwin.lstat(path, &info)
        }

        guard result == 0 else {
            let errorCode = errno
            if errorCode == ENOENT {
                return .missing
            }
            return .unableToCheck(errorCode)
        }

        let fileType = info.st_mode & mode_t(S_IFMT)

        if fileType == mode_t(S_IFREG) { return .regularFile }
        if fileType == mode_t(S_IFDIR) { return .directory }
        if fileType == mode_t(S_IFLNK) { return .symbolicLink }
        return .other
    }

    // MARK: - Shared conservative queue parsing

    /// 供诊断旧签名与检测服务共用的保守缺失判定。
    static func isMissingQueueResponse(
        _ output: String,
        queueName: String
    ) -> Bool {
        guard output.contains(queueName) else {
            return false
        }

        let normalized = output.lowercased()

        let knownMissingMarkers = [
            "目的位置名称无效",
            "无效的目的位置名称",
            "unknown destination",
            "invalid destination",
            "unknown printer",
            "printer or class does not exist",
            "printer does not exist",
            "no such printer"
        ]

        return knownMissingMarkers.contains {
            normalized.contains($0.lowercased())
        }
    }

}
