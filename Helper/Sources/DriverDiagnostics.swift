import Foundation

enum DriverDiagnostics {

    static let expectedCUPSFilterLine =
        "*cupsFilter: \"application/vnd.cups-raster 0 /usr/local/libexec/cups/filter/rastertoqpdl\""

    private static let systemFilterPath =
        "/usr/local/libexec/cups/filter/rastertoqpdl"

    /// 唯一读事实入口：所有系统事实来自传入快照，不再重复执行命令或哈希。
    /// 所有 DiagnosticItem 的 id、标题、文案与 guidance() 均保持原样。
    static func run(
        configuration: InstallConfigurationSnapshot?,
        snapshot: DetectionSnapshot
    ) -> DiagnosticReport {
        var items: [DiagnosticItem] = []

        guard snapshot.driverRootResolved else {
            items.append(item(
                "app.resources.location",
                "定位 App 内嵌资源",
                .abnormal,
                "无法从固定 CLI 的运行位置定位驱动资源目录",
                "固定 CLI 会优先使用 PKG 安装目录，也会查找外层 App 的资源目录。",
                expected: "App.app/Contents/Resources",
                actual: "无法定位"
            ))

            return makeReport(items)
        }

        checkManifest(snapshot, into: &items)
        checkEmbeddedFilter(snapshot, into: &items)
        checkEmbeddedPPD(snapshot, into: &items)
        checkSystemFilter(snapshot, into: &items)
        checkCUPS(snapshot, into: &items)

        if let configuration {
            items.append(item(
                "printer.configuration",
                "打印机配置",
                .normal,
                "已载入 App 中的打印机配置",
                "显示名称：\(configuration.displayName)；队列名称：\(configuration.queueName)。",
                expected: "App 提供的打印机配置",
                actual: "配置已提供"
            ))

            if (try? PrinterConfiguration.validatedQueueName(
                configuration.queueName
            )) != nil {
                checkSystemPPD(snapshot, into: &items)
                checkQueue(snapshot, configuration: configuration, into: &items)
                if let connection = snapshot.printerConnection {
                    let confirmation = connection.identityConfirmation
                    items.append(DiagnosticItem(
                        id: "printer.connection",
                        title: "打印机连接",
                        status: confirmation.map { $0 ? .normal : .abnormal } ?? .unableToCheck,
                        summary: connection.displayMessage,
                        details: "通过 IPP 查询已保存的打印机地址。",
                        expected: "HP Laser 102w",
                        actual: nil,
                        impact: nil,
                        recommendation: connection.guidance
                    ))
                }
            } else {
                items.append(item(
                    "printer.configuration.queueName",
                    "打印机配置",
                    .abnormal,
                    "队列名称不符合 CUPS 命名要求，未检查队列相关项目",
                    "无法用当前配置定位系统队列和 PPD。",
                    expected: "合法的 CUPS 队列名称",
                    actual: configuration.queueName
                ))
            }
        } else {
            items.append(item(
                "printer.configuration",
                "打印机配置",
                .warning,
                "未选择打印机配置，未检查队列和 PPD",
                "诊断需要 App 中已保存的打印机配置来定位目标队列，不使用固定开发机队列。",
                expected: "App 提供的打印机配置",
                actual: "未提供"
            ))
        }

        var report = makeReport(items)
        report.bundledDriverVersion = snapshot.bundledDriverVersion
        return report
    }

    // MARK: - App resource location

    private static func locateAppResources() -> URL? {
        AppResourceLocator.locateDriverRoot(preferPKG: true)
    }

    // MARK: - Embedded resources

    private static func checkManifest(
        _ snapshot: DetectionSnapshot,
        into items: inout [DiagnosticItem]
    ) {
        let errors = snapshot.manifestErrors
        let valid = snapshot.manifestValid == .success
        let abnormal = snapshot.manifestValid != .success

        items.append(item(
            "embedded.manifest",
            "内嵌驱动清单",
            valid ? .normal : (abnormal && snapshot.manifestValid == .unknown
                ? .unableToCheck : .abnormal),
            valid
                ? "驱动清单结构、产品身份及资源哈希均通过校验"
                : "驱动清单与当前产品配置不一致",
            valid
                ? "使用 Shared 中的统一 Manifest 解码和可信配置校验。"
                : "校验失败：" + errors.joined(separator: "；"),
            expected: "HP Laser 102w / arm64 / 当前编译期可信资源哈希",
            actual: valid ? "全部匹配" : "存在不匹配字段"
        ))
    }

    private static func checkEmbeddedFilter(
        _ snapshot: DetectionSnapshot,
        into items: inout [DiagnosticItem]
    ) {
        let resource = snapshot.embeddedFilter
        let exists = resource.exists && resource.isRegularFileWithoutSymlink

        guard exists else {
            items.append(item(
                "embedded.filter.exists",
                "内嵌打印过滤器",
                .abnormal,
                "App 内未找到有效的 rastertoqpdl 普通文件",
                "过滤器是该驱动完成 Raster 到 QPDL 转换所需的核心文件。",
                expected: "arm64/rastertoqpdl（普通文件，无符号链接）",
                actual: "文件不存在、类型异常或路径包含符号链接"
            ))
            return
        }

        let hash = resource.sha256
        let hashStatus: DiagnosticStatus = resource.matches == .success
            ? .normal
            : (resource.matches == .unknown ? .unableToCheck : .abnormal)

        items.append(item(
            "embedded.filter.hash",
            "内嵌过滤器完整性",
            hashStatus,
            hashStatus == .normal
                ? "内嵌过滤器 SHA256 匹配"
                : (hashStatus == .unableToCheck
                    ? "无法计算内嵌过滤器 SHA256"
                    : "内嵌过滤器 SHA256 不匹配"),
            "使用 Shared 中的流式 SHA256 和编译期可信值进行完整性校验。",
            expected: DriverResourceIntegrity.expectedFilterSHA256,
            actual: hash
        ))

        let architecture = resource.fileType
        let isArm64 = architecture?.contains("arm64") == true

        items.append(item(
            "embedded.filter.architecture",
            "内嵌过滤器架构",
            isArm64 ? .normal : .abnormal,
            isArm64 ? "内嵌过滤器包含 arm64 架构" : "无法确认内嵌过滤器为 arm64",
            architecture ?? "无法读取文件类型信息。",
            expected: "Mach-O arm64",
            actual: architecture
        ))

        let executable = resource.hasExecutableBit ?? false

        items.append(item(
            "embedded.filter.permissions",
            "内嵌过滤器执行权限",
            executable ? .normal : .warning,
            executable ? "内嵌过滤器具有执行权限" : "内嵌过滤器没有执行权限",
            "检查文件是否至少具有一个执行权限位。",
            expected: "具有执行权限",
            actual: resource.permissions.map { String(format: "%04o", $0) }
        ))
    }

    private static func checkEmbeddedPPD(
        _ snapshot: DetectionSnapshot,
        into items: inout [DiagnosticItem]
    ) {
        let resource = snapshot.embeddedPPD
        let exists = resource.exists && resource.isRegularFileWithoutSymlink

        guard exists else {
            items.append(item(
                "embedded.ppd.exists",
                "内嵌 PPD 文件",
                .abnormal,
                "未找到、类型异常或无法读取 HP-Laser-102w.ppd",
                "要求 PPD 为普通文件，且路径各级组件均不是符号链接。",
                expected: "PPD/HP-Laser-102w.ppd（普通文件，无符号链接）",
                actual: "文件不存在、路径不安全或不可读"
            ))
            return
        }

        items.append(item(
            "embedded.ppd.exists",
            "内嵌 PPD 文件",
            .normal,
            "内嵌 PPD 文件存在且可读取",
            "已成功读取 PPD 文本。",
            expected: "可读取的 PPD 文件",
            actual: "读取成功"
        ))

        let hashMatches = resource.matches == .success

        items.append(item(
            "embedded.ppd.hash",
            "内嵌 PPD 完整性",
            hashMatches ? .normal : .abnormal,
            hashMatches ? "内嵌 PPD SHA256 匹配" : "内嵌 PPD SHA256 不匹配",
            "使用 Shared 中的流式 SHA256 和编译期可信值校验内嵌 PPD。",
            expected: DriverResourceIntegrity.expectedPPDSHA256,
            actual: resource.sha256
        ))

        checkPPDConfiguration(
            snapshot.embeddedPPDConfiguration,
            prefix: "embedded.ppd",
            titlePrefix: "内嵌 PPD",
            into: &items
        )
    }

    // MARK: - Installed resources

    private static func checkSystemFilter(
        _ snapshot: DetectionSnapshot,
        into items: inout [DiagnosticItem]
    ) {
        let resource = snapshot.systemFilter

        guard resource.exists else {
            items.append(item(
                "system.filter.exists",
                "系统过滤器",
                .notInstalled,
                "系统安装位置未找到 rastertoqpdl",
                "尚未检测到安装在预期路径的打印过滤器。",
                expected: systemFilterPath,
                actual: "文件不存在"
            ))
            return
        }

        let hash = resource.sha256
        let hashStatus: DiagnosticStatus = hash == nil
            ? .unableToCheck
            : (resource.matches == .success ? .normal : .abnormal)

        items.append(item(
            "system.filter.hash",
            "系统过滤器完整性",
            hashStatus,
            hashStatus == .normal
                ? "系统过滤器 SHA256 与内嵌版本一致"
                : (hashStatus == .unableToCheck
                    ? "无法计算系统过滤器 SHA256"
                    : "系统过滤器 SHA256 与内嵌版本不一致"),
            "仅比较文件摘要，不修改系统文件。",
            expected: DriverResourceIntegrity.expectedFilterSHA256,
            actual: hash
        ))

        let architecture = resource.fileType
        let isArm64 = architecture?.contains("arm64") == true

        items.append(item(
            "system.filter.architecture",
            "系统过滤器架构",
            isArm64 ? .normal : .abnormal,
            isArm64 ? "系统过滤器包含 arm64 架构" : "无法确认系统过滤器为 arm64",
            architecture ?? "无法读取文件类型信息。",
            expected: "Mach-O arm64",
            actual: architecture
        ))

        let executable = resource.hasExecutableBit ?? false
        let ownershipOK = resource.ownershipDescription?.contains("owner=root") == true &&
            resource.ownershipDescription?.contains("group=wheel") == true
        let permissionStatus: DiagnosticStatus =
            executable && ownershipOK ? .normal : .warning

        items.append(item(
            "system.filter.permissions",
            "系统过滤器权限与归属",
            permissionStatus,
            permissionStatus == .normal
                ? "系统过滤器具有执行权限，归属为 root:wheel"
                : "系统过滤器权限或文件归属与预期不一致",
            "检查执行权限以及文件所有者和用户组。",
            expected: "root:wheel，具有执行权限",
            actual: resource.ownershipDescription ?? "未知"
        ))
    }

    private static func checkSystemPPD(
        _ snapshot: DetectionSnapshot,
        into items: inout [DiagnosticItem]
    ) {
        let resource = snapshot.systemPPD
        let ppdPath = resource.path.isEmpty
            ? "/etc/cups/ppd/unknown.ppd"
            : resource.path

        guard resource.exists else {
            items.append(item(
                "system.ppd.exists",
                "目标队列 PPD",
                .notInstalled,
                "未找到或无法读取目标队列的 PPD 文件",
                "本项只检查 App 配置队列 \(ppdPath) 对应的 PPD，不会检查或修改其他队列。",
                expected: ppdPath,
                actual: "文件不存在或不可读"
            ))
            return
        }

        items.append(item(
            "system.ppd.exists",
            "目标队列 PPD",
            .normal,
            "目标队列 PPD 存在且可读取",
            "已成功读取队列的 PPD 文件。",
            expected: ppdPath,
            actual: "读取成功"
        ))

        let hash = resource.sha256
        let hashMatches = resource.matches == .success

        items.append(item(
            "system.ppd.hash",
            "目标队列 PPD 完整性",
            hashMatches ? .normal : .warning,
            hashMatches ? "系统 PPD 与内嵌版本一致" : "系统 PPD 与内嵌版本不一致",
            hashMatches
                ? "目标队列当前使用的 PPD 与应用内嵌版本的 SHA-256 一致。"
                : "目标队列当前使用的 PPD 与应用内嵌版本的 SHA-256 不一致。哈希差异只能证明文件内容不同，不能单独证明文件损坏或打印功能异常。",
            expected: DriverResourceIntegrity.expectedPPDSHA256,
            actual: hash,
            impact: hashMatches
                ? nil
                : "该队列仍在使用当前系统中的 PPD。若打印配置检查均正常且实际打印正常，通常不需要仅因哈希差异而更换文件；若出现打印异常，应结合队列配置、过滤器和驱动版本进一步排查。",
            recommendation: hashMatches
                ? nil
                : "暂不自动覆盖或替换 PPD。先确认打印是否正常；如有故障，再备份当前 PPD，核对其来源和版本，并在明确原因后制定针对性修复方案。"
        ))

        checkPPDConfiguration(
            snapshot.systemPPDConfiguration,
            prefix: "system.ppd",
            titlePrefix: "目标队列 PPD",
            into: &items
        )
    }

    private static func checkPPDConfiguration(
        _ checks: [String: Bool],
        prefix: String,
        titlePrefix: String,
        into items: inout [DiagnosticItem]
    ) {
        let definitions: [(String, String, String)] = [
            ("cupsFilter", "过滤器路径", expectedCUPSFilterLine),
            ("resolution", "默认分辨率", "*DefaultResolution: 300dpi"),
            ("colorDevice", "设备颜色配置", "*ColorDevice: False"),
            ("colorSpace", "默认颜色空间", "*DefaultColorSpace: Gray")
        ]

        for (id, title, expectedLine) in definitions {
            let matched = checks[id] == true

            items.append(item(
                "\(prefix).\(id)",
                "\(titlePrefix)：\(title)",
                matched ? .normal : .warning,
                matched ? "配置与当前驱动预期一致" : "配置与当前驱动预期不一致",
                "按 PPD 中的完整配置行进行匹配。",
                expected: expectedLine,
                actual: matched ? "匹配" : "未匹配"
            ))
        }
    }

    // MARK: - CUPS and queue

    private static func checkCUPS(
        _ snapshot: DetectionSnapshot,
        into items: inout [DiagnosticItem]
    ) {
        if snapshot.scheduler == .success {
            items.append(item(
                "cups.scheduler",
                "CUPS 调度服务",
                .normal,
                "CUPS 调度服务能够响应",
                snapshot.schedulerDetail.isEmpty
                    ? "lpstat -r 执行成功。"
                    : snapshot.schedulerDetail,
                expected: "调度服务正常响应",
                actual: "命令执行成功"
            ))
        } else {
            items.append(item(
                "cups.scheduler",
                "CUPS 调度服务",
                .abnormal,
                "无法确认 CUPS 调度服务正常运行",
                snapshot.schedulerDetail.isEmpty
                    ? "无法启动 /usr/bin/lpstat。"
                    : snapshot.schedulerDetail,
                expected: "lpstat -r 返回成功",
                actual: "状态未知"
            ))
        }
    }

    private static func checkQueue(
        _ snapshot: DetectionSnapshot,
        configuration: InstallConfigurationSnapshot,
        into items: inout [DiagnosticItem]
    ) {
        guard let queue = snapshot.targetQueue else {
            items.append(item(
                "cups.queue.exists",
                "目标打印队列",
                configuration.queueName == snapshot.targetQueueName
                    ? .unableToCheck
                    : .notInstalled,
                "未检测到 App 配置的打印队列 \(configuration.queueName)",
                "目标队列尚未创建。本诊断只读，不会创建队列。",
                expected: configuration.queueName,
                actual: "不存在"
            ))
            return
        }

        let status: DiagnosticStatus
        let summary: String

        switch queue.exists {
        case .unknown:
            items.append(item(
                "cups.queue.exists",
                "目标打印队列",
                .unableToCheck,
                "无法可靠判断目标队列是否存在",
                "查询失败不等同于队列不存在；不会据此创建、修改或删除队列。",
                expected: "\(queue.queueName) 存在且启用",
                actual: "状态未知"
            ))
            appendDeviceItem(queue, configuration: configuration, into: &items)
            return

        case .failure:
            items.append(item(
                "cups.queue.exists",
                "目标打印队列",
                .notInstalled,
                "未检测到 App 配置的打印队列 \(queue.queueName)",
                "目标队列尚未创建。本诊断只读，不会创建队列。",
                expected: queue.queueName,
                actual: "不存在"
            ))
            return

        case .success:
            switch queue.enabled {
            case .failure:
                status = .warning
                summary = "目标队列存在，但当前处于停用状态"
            case .success:
                status = .normal
                summary = "目标队列存在且报告为启用状态"
            case .unknown:
                status = .warning
                summary = "目标队列存在，但无法可靠识别其启用状态"
            }
        }

        let output = queue.detail

        items.append(item(
            "cups.queue.exists",
            "目标打印队列",
            status,
            summary,
            output,
            expected: "\(queue.queueName) 存在且启用",
            actual: output.isEmpty ? "已存在" : output
        ))

        appendDeviceItem(queue, configuration: configuration, into: &items)
    }

    private static func appendDeviceItem(
        _ queue: QueueDetection,
        configuration: InstallConfigurationSnapshot,
        into items: inout [DiagnosticItem]
    ) {
        guard let deviceURI = queue.deviceURI else {
            items.append(item(
                "cups.queue.device",
                "打印队列设备配置",
                .unableToCheck,
                "未能读取队列设备 URI",
                "无法确认队列设备 URI 是否与 App 配置一致。",
                expected: "可读取的设备 URI",
                actual: "未配置或无法读取"
            ))
            return
        }

        let matches = PrinterDeviceURI.matches(deviceURI, configuration.deviceURI)

        items.append(item(
            "cups.queue.device",
            "打印队列设备配置",
            matches ? .normal : .warning,
            matches
                ? "队列设备 URI 与 App 配置一致"
                : "队列设备 URI 与 App 配置不一致",
            "只读对照，不会连接打印机，也不会修改队列；设备 URI 内容不会写入诊断报告。",
            expected: "与 App 配置一致",
            actual: matches ? "一致" : "不一致"
        ))
    }

    // MARK: - Diagnostic guidance

    private static func guidance(
        for id: String,
        status: DiagnosticStatus,
        summary: String
    ) -> (impact: String?, recommendation: String?) {
        if id.hasPrefix("embedded.ppd.") &&
            id != "embedded.ppd.exists" &&
            id != "embedded.ppd.hash" {
            return (
                "App 内嵌 PPD 的配置与当前驱动预期不一致，可能影响打印参数或过滤器调用。",
                "不要手动修改内嵌资源。重新核对驱动资源版本及构建来源，确认配置正确后再考虑后续安装。"
            )
        }

        if id.hasPrefix("system.ppd.") &&
            id != "system.ppd.exists" &&
            id != "system.ppd.hash" {
            return (
                "正式队列 PPD 的配置与当前驱动预期不一致，可能影响打印数据转换、分辨率或灰度输出。",
                "先备份当前队列 PPD，核对该配置与实际打印需求；不要仅凭单项差异自动覆盖 PPD。"
            )
        }

        switch id {
        case "app.resources.location":
            return (
                "无法定位驱动资源目录，后续内嵌资源完整性检查无法进行。",
                "确认 PKG 已安装到 /Library/Printers/HP-Laser-102w，或开发模式下 App.app/Contents/Resources/Drivers/HP-Laser-102w 完整；重新构建或安装完整产物后再诊断。"
            )

        case "embedded.manifest":
            return (
                "内嵌驱动清单缺失、不可读或未通过可信配置校验，无法可靠确认驱动资源身份及完整性。",
                "不要继续使用这份未经验证的驱动资源。检查构建产物和资源来源，必要时从可信源码重新构建 App。"
            )

        case "embedded.filter.exists":
            return (
                "App 缺少驱动核心打印过滤器，无法完成 Raster 到 QPDL 的转换。",
                "检查 Drivers/HP-Laser-102w/arm64/rastertoqpdl 是否正确打包到 PKG 资源目录或 App 资源目录；从可信源码重新构建，不要从来源不明处补文件。"
            )

        case "embedded.filter.hash":
            if status == .unableToCheck {
                return (
                    "无法确认 App 内过滤器是否与编译期可信版本一致，驱动资源完整性尚未得到验证。",
                    "检查文件读取权限及 App 包完整性，重新执行诊断；在确认摘要前不要将该资源用于安装。"
                )
            }
            return (
                "App 内过滤器内容与编译期可信摘要不一致，可能不是预期的驱动二进制。",
                "不要使用或安装该过滤器。核对资源来源，并从可信源码重新构建。"
            )

        case "embedded.filter.architecture":
            return (
                "App 内过滤器无法确认包含 Apple Silicon 所需的 arm64 架构，可能无法在当前设备运行。",
                "检查过滤器实际文件类型及构建架构，确保打包的是可信的 arm64 Mach-O 文件。"
            )

        case "embedded.filter.permissions":
            return (
                "App 内过滤器没有执行权限，可能无法被打印系统启动。",
                "检查构建阶段的文件权限设置，确保打包资源具有执行权限，然后重新构建 App。"
            )

        case "embedded.ppd.exists":
            return (
                "App 缺少可读取的内嵌 PPD，无法验证或提供预期的打印机配置。",
                "检查 PPD 资源是否正确加入 App 包，并从可信源码重新构建。"
            )

        case "embedded.ppd.hash":
            return (
                "App 内 PPD 与编译期可信摘要不一致，无法确认内嵌打印配置是否为预期版本。",
                "不要继续使用未经验证的内嵌 PPD；核对资源来源和构建过程后重新生成 App。"
            )

        case "system.filter.exists":
            return (
                "预期安装位置没有找到打印过滤器，当前驱动安装不完整或尚未安装，打印任务可能无法完成格式转换。",
                "先确认是否尚未安装驱动；如需安装，等待安装门禁开放并通过完整预检后，再使用管理工具执行。"
            )

        case "system.filter.hash":
            if status == .unableToCheck {
                return (
                    "无法读取或计算系统过滤器摘要，暂时不能确认已安装二进制的完整性。",
                    "检查文件是否可读取及诊断进程权限，重新诊断；不要因无法计算摘要就直接覆盖文件。"
                )
            }
            return (
                "系统过滤器与 App 内编译期可信版本不同，可能是不同版本或文件被修改；摘要差异本身不能证明文件损坏。",
                "核对当前驱动版本和文件来源。若打印正常，不要仅因哈希差异替换文件；若有故障，再结合版本及日志排查。"
            )

        case "system.filter.architecture":
            return (
                "系统过滤器无法确认包含 arm64 架构，可能无法在当前 Apple Silicon 环境运行。",
                "核对系统过滤器的实际文件类型和来源；确认架构不兼容后，再制定受控修复方案。"
            )

        case "system.filter.permissions":
            return (
                "系统过滤器的执行权限或 root:wheel 归属不符合预期，可能导致 CUPS 无法安全或正常启动过滤器。",
                "先核对文件来源、权限和归属。不要直接递归修改系统目录权限；确认原因后再制定最小范围修复方案。"
            )

        case "system.ppd.exists":
            return (
                "正式队列对应的 PPD 缺失或不可读取，CUPS 可能无法按预期配置该打印队列。",
                "确认正式队列及其 PPD 文件是否存在；先备份现有配置，再核对队列和驱动版本，不要直接删除或重建队列。"
            )

        case "system.ppd.hash":
            return (nil, nil) // 保留已有的专项说明。

        case "cups.scheduler":
            return (
                "无法确认 CUPS 调度服务正常响应，打印队列管理和打印任务处理可能不可用。",
                "检查 macOS 的打印系统状态及 lpstat 错误信息；确认服务异常后再通过系统支持的方式处理，不要直接重置打印系统。"
            )

        case "cups.queue.exists":
            if summary.contains("停用") {
                return (
                    "正式打印队列当前处于停用状态，提交的打印任务可能无法正常处理。",
                    "确认是否为主动暂停；如非预期，再检查队列错误和打印机连接情况，确认原因后再启用队列。"
                )
            }
            return (
                "未找到正式队列，或无法可靠识别队列启用状态，当前不能确认打印队列可正常接收任务。",
                "检查队列名称和 CUPS 返回信息；若队列尚未创建，先确认驱动安装状态，不要在诊断阶段自动创建或修改队列。"
            )

        case "cups.queue.device":
            return (
                "未能确认正式队列配置了设备 URI，CUPS 可能无法确定打印任务的目标设备。",
                "检查打印机连接方式及队列设备配置；设备 URI 涉及连接信息，不应在诊断报告中明文暴露。"
            )

        default:
            break
        }

        switch status {
        case .normal:
            return (nil, nil)
        case .warning:
            return (
                "检测结果与预期存在差异，可能影响对应项目的功能；仅凭当前检查不能进一步确认实际故障。",
                "结合实际使用情况、预期值和检测结果核对原因，不要仅凭警告自动修改系统配置。"
            )
        case .abnormal:
            return (
                "该项关键检查未通过，对应功能可能无法正常工作。",
                "先核对检测详情和文件来源，确认故障原因后再进行针对性修复。"
            )
        case .notInstalled:
            return (
                "未检测到预期组件，依赖该组件的功能可能不可用。",
                "确认组件是否确实需要安装；如需安装，等待安装门禁开放并通过预检后再操作。"
            )
        case .unableToCheck:
            return (
                "当前无法完成该项检查，因此不能确认对应组件或功能状态。",
                "检查权限、文件可读性及诊断命令执行结果，修复检查条件后重新诊断。"
            )
        }
    }

    private static func item(
        _ id: String,
        _ title: String,
        _ status: DiagnosticStatus,
        _ summary: String,
        _ details: String,
        expected: String? = nil,
        actual: String? = nil,
        impact: String? = nil,
        recommendation: String? = nil
    ) -> DiagnosticItem {
        let fallback: (impact: String?, recommendation: String?) =
            status == .normal
            ? (nil, nil)
            : guidance(
                for: id,
                status: status,
                summary: summary
            )

        return DiagnosticItem(
            id: id,
            title: title,
            status: status,
            summary: summary,
            details: details,
            expected: expected,
            actual: actual,
            impact: impact ?? fallback.impact,
            recommendation: recommendation ?? fallback.recommendation
        )
    }

    private static func makeReport(
        _ items: [DiagnosticItem]
    ) -> DiagnosticReport {
        let overall: DiagnosticStatus

        if items.contains(where: { $0.status == .abnormal }) {
            overall = .abnormal
        } else if items.contains(where: {
            $0.status == .warning ||
            $0.status == .notInstalled ||
            $0.status == .unableToCheck
        }) {
            overall = .warning
        } else {
            overall = .normal
        }

        return DiagnosticReport(
            generatedAt: Date(),
            overallStatus: overall,
            items: items
        )
    }
}
