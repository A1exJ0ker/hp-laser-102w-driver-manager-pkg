import SwiftUI
import AppKit
import UniformTypeIdentifiers

private enum ManualPrinterInputMode: String, CaseIterable, Identifiable {
    case fields
    case advancedURI

    var id: Self { self }
}

private struct PrinterAddressInput {
    var mode: ManualPrinterInputMode = .fields
    var host = ""
    var port = "631"
    var path = "/ipp/print"
    var scheme = "ipp"
    var uri = ""

    init(endpoint: ManualPrinterEndpoint? = nil) {
        guard let endpoint else { return }
        host = endpoint.hostName
        port = String(endpoint.port)
        path = endpoint.resourcePath
        scheme = endpoint.scheme
        uri = endpoint.uriString
    }

    var isEmpty: Bool {
        (mode == .fields ? host : uri).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func endpoint() throws -> ManualPrinterEndpoint {
        switch mode {
        case .fields:
            return try .fromFields(hostName: host, portText: port, resourcePath: path, isSecure: scheme == "ipps")
        case .advancedURI:
            return try .fromAdvancedURI(uri)
        }
    }

}

private struct PrinterAddressFields: View {
    @Binding var input: PrinterAddressInput
    @State private var showsAdvancedURI = false
    @State private var advancedURIError: String?

    var body: some View {
        switch input.mode {
        case .fields:
            TextField("IP 地址或主机名", text: $input.host)
                .textFieldStyle(.roundedBorder)
            HStack {
                Picker("协议", selection: $input.scheme) {
                    Text("IPP").tag("ipp")
                    Text("IPPS").tag("ipps")
                }
                .frame(width: 150)
                TextField("端口", text: $input.port)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
            }
            TextField("IPP 资源路径", text: $input.path)
                .textFieldStyle(.roundedBorder)
            DisclosureGroup("高级 URI", isExpanded: $showsAdvancedURI) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("ipp://192.168.1.100:631/ipp/print", text: $input.uri)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Button("使用此 URI") {
                            useAdvancedURI()
                        }
                        Button("由当前地址生成") {
                            fillAdvancedURIFromFields()
                        }
                    }
                    if let advancedURIError {
                        Text(advancedURIError)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }
                .padding(.top, 6)
            }
            .font(.callout)
        case .advancedURI:
            Text("当前使用高级 URI")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField("ipp://192.168.1.100:631/ipp/print", text: $input.uri)
                .textFieldStyle(.roundedBorder)
            HStack {
                Button("改回主机与端口") {
                    useHostAndPort()
                }
            }
            if let advancedURIError {
                Text(advancedURIError)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        }
    }

    private func useAdvancedURI() {
        do {
            _ = try ManualPrinterEndpoint.fromAdvancedURI(input.uri)
            input.mode = .advancedURI
            advancedURIError = nil
            showsAdvancedURI = false
        } catch {
            advancedURIError = error.localizedDescription
        }
    }

    private func fillAdvancedURIFromFields() {
        guard let endpoint = try? input.endpoint() else {
            advancedURIError = "请先填写有效的主机、端口和 IPP 资源路径。"
            return
        }
        input.uri = endpoint.uriString
        advancedURIError = nil
    }

    private func useHostAndPort() {
        guard let endpoint = try? input.endpoint() else {
            advancedURIError = input.uri.isEmpty
                ? "请先输入完整的打印机 URI。"
                : ManualPrinterInputError.malformedURI.errorDescription
            return
        }
        input = PrinterAddressInput(endpoint: endpoint)
        advancedURIError = nil
    }
}

private struct PendingCLIWrite: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirmLabel: String
    let action: @MainActor () async -> Void
}

struct ContentView: View {

    @StateObject private var cliReadiness = HP102WCTLCLIReadinessManager()
    @StateObject private var printerDiscovery = PrinterDiscoveryManager()
    @StateObject private var printerConfigurations = PrinterConfigurationStore()
    @StateObject private var cupsQueueDiscovery = CUPSQueueDiscoveryManager()
    private let cliService = HP102WCTLClientService()

    @State private var editingConfigurationID: UUID?
    @State private var configurationAddress = PrinterAddressInput()
    @State private var configurationPrinterUUID: UUID?
    @State private var configurationDisplayName = ""
    @State private var configurationQueueName = ""
    @State private var configurationError: String?
    @State private var configurationStatus: String?
    @State private var isCheckingConfigurationAddress = false
    @State private var isRepairingQueue = false
    @State private var queueRepairStatus: String?
    @State private var isRemovingResources = false
    @State private var removalStatus: String?
    @State private var recentDiagnosticFailures: [[String: String]] = []

    @State private var diagnosticReport: DiagnosticReport?
    @State private var isRestoringPPD = false
    @State private var diagnosedConfigurationToken: String?
    @State private var diagnosticStatus = "尚未诊断"
    @State private var diagnosticError: String?
    @State private var isDiagnosing = false
    @State private var diagnosticExportStatus: String?
    @State private var isExportingDiagnostic = false

    @State private var installPreflightReport: InstallPreflightReport?
    @State private var preflightConfigurationID: UUID?
    @State private var installPreflightStatus = "尚未检查"
    @State private var installPreflightError: String?
    @State private var isCheckingInstallPreflight = false
    @State private var isSubmittingInstallRequest = false
    @State private var installExecutionRequestMessage: String?
    @State private var installationVerification: PostInstallVerificationReport?
    @State private var verifiedPrintConfiguration: InstallConfigurationSnapshot?
    @State private var pendingCLIWrite: PendingCLIWrite?
    @State private var cliWriteInFlight = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 14) {
                    Image(systemName: "printer")
                        .font(.system(size: 28, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 52, height: 52)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("HP Laser 102w")
                            .font(.largeTitle.weight(.semibold))
                        Text("驱动安装与维护")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.bottom, 4)

                cliReadinessSection
                printerDiscoverySection
                printerConfigurationSection
                installPreflightSection
                if let verifiedPrintConfiguration,
                   verifiedPrintConfiguration.changeToken == selectedPrinterConfiguration?.changeToken {
                    TestPrintSection(configuration: verifiedPrintConfiguration)
                        .id(verifiedPrintConfiguration.changeToken)
                }
                cupsQueueSection
                diagnosticSection
                GroupBox {
                    DisclosureGroup {
                        removalSection
                        .padding(.top, 10)
                    } label: {
                        Label("技术详情与维护", systemImage: "gearshape")
                            .font(.headline)
                    }
                }
            }
            .font(.body)
            .padding(28)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .frame(minWidth: 620, minHeight: 600)
        .task {
            printerDiscovery.monitorNetworkChanges()
            cliReadiness.refresh()
            refreshCUPSQueues()
        }
        .alert("确认操作", isPresented: Binding(
            get: { pendingCLIWrite != nil },
            set: { if !$0 { pendingCLIWrite = nil } }
        )) {
            if let write = pendingCLIWrite {
                Button(write.confirmLabel, role: .destructive) {
                    let action = write.action
                    pendingCLIWrite = nil
                    Task { await action() }
                }
            }
            Button("取消", role: .cancel) { pendingCLIWrite = nil }
        } message: {
            Text(pendingCLIWrite?.message ?? "")
        }
    }


    private var cupsQueueSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(
                        cupsQueueDiscovery.isRefreshing
                            ? "正在只读检查现有打印队列……"
                            : "系统打印队列"
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                    Spacer()

                    Button {
                        refreshCUPSQueues()
                    } label: {
                        Label("刷新队列", systemImage: "arrow.clockwise")
                    }
                    .disabled(cupsQueueDiscovery.isRefreshing)
                }

                if let queueRepairStatus {
                    Text(queueRepairStatus).font(.callout)
                }
                if let report = cupsQueueDiscovery.report {
                    if let error = report.errorMessage {
                        Text(error)
                            .font(.callout)
                            .foregroundStyle(.red)
                    } else if report.queues.isEmpty {
                        Text("当前没有识别到 CUPS 打印队列。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(report.queues) { queue in
                            VStack(alignment: .leading, spacing: 7) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(queue.queueName)
                                        .fontWeight(.medium)

                                    Spacer()

                                    Text(queue.ownership.displayName)
                                        .font(.callout)
                                        .foregroundStyle(
                                            queue.ownership == .appManaged
                                                ? Color.green
                                                : Color.secondary
                                        )
                                    if queue.ownership == .appManaged {
                                        Menu("维护") {
                                            if queue.missingFilterPaths.isEmpty {
                                                ForEach(
                                                    QueueStateRepair.allCases.filter { $0.applies(to: queue) }
                                                ) { repair in
                                                    Button(repair.title) {
                                                        confirmRepairQueueState(
                                                            queue.queueName,
                                                            operation: repair
                                                        )
                                                    }
                                                }
                                                Divider()
                                            }
                                            Button("移除队列", role: .destructive) {
                                                confirmRemoveManagedQueue(queue.queueName)
                                            }
                                        }
                                        .fixedSize()
                                        .disabled(isRemovingResources || cliWriteInFlight)
                                    }
                                }

                                Text(queueStateDescription(queue))
                                    .font(.callout)
                                    .foregroundStyle(queue.needsAttention ? Color.orange : Color.green)

                                if let deviceURI = queue.redactedDeviceURI {
                                    Text(deviceURI)
                                        .font(.system(.callout, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }

                                Text(queueIssueSummary(queue))
                                    .font(.callout)
                                    .foregroundStyle(queue.needsAttention ? Color.orange : Color.secondary)
                                    .fixedSize(horizontal: false, vertical: true)

                                DisclosureGroup("技术详情") {
                                    VStack(alignment: .leading, spacing: 5) {
                                        if let model = queue.modelDescription {
                                            InfoRow(title: "PPD 型号", value: model)
                                        }
                                        InfoRow(
                                            title: "PPD",
                                            value: queue.ppdExists
                                                ? (queue.ppdReadable
                                                    ? "可读取"
                                                    : "不可读取")
                                                : "缺失"
                                        )
                                        InfoRow(
                                            title: "PPD 路径",
                                            value: queue.ppdPath
                                        )

                                        if !queue.missingFilterPaths.isEmpty {
                                            InfoRow(
                                                title: "缺失过滤器",
                                                value: queue.missingFilterPaths.joined(separator: "、")
                                            )
                                        }

                                        if !queue.duplicateQueueNames.isEmpty {
                                            InfoRow(
                                                title: "相同设备 URI 的队列",
                                                value: queue.duplicateQueueNames.joined(separator: "、")
                                            )
                                        }

                                        if queue.cupsFilterPaths.isEmpty {
                                            Text("PPD 未声明 cupsFilter。")
                                                .foregroundStyle(.secondary)
                                        } else {
                                            ForEach(
                                                queue.cupsFilterPaths,
                                                id: \.self
                                            ) { path in
                                                Text(path)
                                                    .font(.system(.callout, design: .monospaced))
                                                    .textSelection(.enabled)
                                            }
                                        }

                                        if !queue.detail.isEmpty {
                                            Text(queue.detail)
                                                .font(.callout)
                                                .foregroundStyle(.secondary)
                                                .textSelection(.enabled)
                                        }
                                    }
                                    .padding(.top, 4)
                                }
                                .font(.callout)
                            }
                            .padding(.vertical, 6)

                            if queue.id != report.queues.last?.id {
                                Divider()
                            }
                        }
                    }

                    if !report.configuredQueues.isEmpty {
                        Divider()

                        Text("App 配置与系统队列对照")
                            .font(.callout)
                            .foregroundStyle(.secondary)

                        ForEach(report.configuredQueues) { status in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(status.queueName)
                                        .font(.callout)
                                        .fontWeight(.medium)

                                    Spacer()

                                    Text(
                                        status.queueExists
                                            ? "系统中存在"
                                            : "系统中未找到"
                                    )
                                    .font(.callout)
                                    .foregroundStyle(
                                        status.queueExists
                                            ? Color.secondary
                                            : Color.orange
                                    )
                                }

                                if let issue = status.issueDescription {
                                    Text(issue)
                                        .font(.callout)
                                        .foregroundStyle(.orange)
                                        .fixedSize(
                                            horizontal: false,
                                            vertical: true
                                        )
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }

                    Text(
                        "检查时间：\(report.generatedAt.formatted(date: .abbreviated, time: .standard))"
                    )
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                } else if !cupsQueueDiscovery.isRefreshing {
                    Text("尚未读取现有打印队列。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        } label: {
            Label("打印队列", systemImage: "externaldrive.connected.to.line.below")
                .font(.headline)
        }
    }

    private func queueStateDescription(_ queue: CUPSQueueSnapshot) -> String {
        let enabled: String

        switch queue.isEnabled {
        case true:
            enabled = "已启用"
        case false:
            enabled = "已停用"
        case nil:
            enabled = "启用状态未知"
        }

        let accepting: String

        switch queue.isAcceptingRequests {
        case true:
            accepting = "正在接受任务"
        case false:
            accepting = "已暂停接受任务"
        case nil:
            accepting = "接受任务状态未知"
        }

        return "\(enabled) · \(accepting)"
    }

    private func queueIssueSummary(_ queue: CUPSQueueSnapshot) -> String {
        var issues: [String] = []

        if queue.inspectionFailed {
            issues.append("无法完成只读检查")
        }
        if !queue.ppdExists {
            issues.append("PPD 缺失")
        } else if !queue.ppdReadable {
            issues.append("PPD 不可读取")
        }
        if !queue.missingFilterPaths.isEmpty {
            issues.append("缺少 \(queue.missingFilterPaths.count) 个过滤器")
        }
        if !queue.duplicateQueueNames.isEmpty {
            issues.append("存在相同设备地址的其他队列")
        }

        return issues.isEmpty ? "未发现问题" : issues.joined(separator: "；")
    }

    private func printerConnectionColor(
        _ state: PrinterConnectionState
    ) -> Color {
        switch state {
        case .notChecked, .checking:
            return .secondary
        case .confirmed:
            return .green
        case .modelMissing, .modelMismatch:
            return .orange
        case .networkUnavailable,
             .portUnavailable,
             .secureConnectionFailed,
             .ippUnavailableOrPathInvalid,
             .responseAbnormal:
            return .red
        }
    }

    private func refreshCUPSQueues() {
        cupsQueueDiscovery.refresh(configurations: printerConfigurations.configurations)
    }

    private func detectionConfiguration(_ configuration: PrinterConfiguration) -> InstallConfigurationSnapshot {
        InstallConfigurationSnapshot(configuration: configuration)
    }

    private var cliReadinessSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text(cliReadiness.readiness.isReady ? "固定 CLI 已就绪" : "固定 CLI 未就绪")
                        .font(.headline)
                    Spacer()
                    Text(cliReadiness.readiness.isReady ? "就绪" : "需要安装 PKG")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(cliReadiness.readiness.isReady ? .green : .orange)
                }

                Text(cliReadiness.readiness.message)
                    .font(.callout)
                    .foregroundStyle(cliReadiness.readiness.isReady ? Color.secondary : Color.orange)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)

                if !cliReadiness.readiness.isReady {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        Text("安装与打开指引")
                            .font(.subheadline.weight(.semibold))
                        Text("1. 安装 HP Laser 102w Driver Manager PKG。PKG 会将固定 CLI 和驱动资源安装到系统位置。")
                        Text("2. 如果 macOS 提示 App 来自未识别的开发者，请在 Finder 中右键点击 App，选择“打开”，然后再次确认打开。普通用户不需要使用终端。")
                        Text("3. 安装完成后点击下方“重新检查 CLI”。App 只会调用固定路径 `/Library/Printers/HP-Laser-102w/bin/hp102wctl`，不会执行任意 shell 命令。")
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Button {
                        cliReadiness.refresh()
                    } label: {
                        Label("重新检查 CLI", systemImage: "arrow.clockwise")
                    }
                    Spacer()
                    Text("固定路径：\(cliReadiness.readiness.status.path)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            .padding(.vertical, 4)
        } label: {
            Label("运行环境", systemImage: "terminal")
                .font(.headline)
        }
    }

    private var printerDiscoverySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(printerDiscovery.isScanning ? "正在扫描局域网打印机…" : printerDiscovery.status)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if printerDiscovery.isScanning {
                        Button("停止扫描") { printerDiscovery.stopScan() }
                    } else {
                        Button {
                            printerDiscovery.startScan()
                        } label: {
                            Label("扫描打印机", systemImage: "dot.radiowaves.left.and.right")
                        }
                    }
                }

                if let error = printerDiscovery.errorMessage {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if printerDiscovery.printers.isEmpty {
                    Text("未发现打印机时，可在下方“我的打印机配置”中直接填写地址。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(printerDiscovery.printers) { printer in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(printer.name)
                                    .font(.callout.weight(.medium))
                                Spacer()
                                Text(printer.modelHint)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let host = printer.hostName, let port = printer.port {
                                Text("\(host):\(port)\(printer.resourcePath ?? "")")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            HStack {
                                Text(printer.ippStatus)
                                    .font(.caption)
                                    .foregroundStyle(printerConnectionColor(printer.connectionState))
                                Spacer()
                                Button("检测") { printerDiscovery.checkIPP(for: printer) }
                                    .disabled(printer.isCheckingIPP)
                                if let endpoint = printer.endpoint {
                                    Button("使用此地址") {
                                        configurationAddress = PrinterAddressInput(endpoint: endpoint)
                                        configurationPrinterUUID = printer.ippPrinterUUID
                                        editingConfigurationID = nil
                                        if configurationDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            configurationDisplayName = printer.name
                                        }
                                        configurationStatus = "已填入扫描到的打印机地址。请检测并保存配置。"
                                        configurationError = nil
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                        if printer.id != printerDiscovery.printers.last?.id {
                            Divider()
                        }
                    }
                }

            }
            .padding(.vertical, 4)
        } label: {
            Label("打印机发现", systemImage: "magnifyingglass")
                .font(.headline)
        }
    }

    private var printerConfigurationSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Text("保存目标打印机配置后，才能执行只读诊断、预检和受管写入操作。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if printerConfigurations.configurations.isEmpty {
                    Text("尚未保存打印机配置。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(printerConfigurations.configurations, id: \.id) { (configuration: PrinterConfiguration) in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(configuration.displayName)
                                    .font(.callout.weight(.medium))
                                Spacer()
                                if selectedPrinterConfiguration?.id == configuration.id {
                                    Text("当前预检目标")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                }
                                Button("选择") {
                                    preflightConfigurationID = configuration.id
                                    installPreflightReport = nil
                                    installationVerification = nil
                                    verifiedPrintConfiguration = nil
                                    installPreflightStatus = "已选择配置，尚未检查"
                                    installPreflightError = nil
                                }
                                Button("编辑") {
                                    beginEditingConfiguration(configuration)
                                }
                                Button("删除", role: .destructive) {
                                    printerConfigurations.remove(id: configuration.id)
                                    if preflightConfigurationID == configuration.id {
                                        preflightConfigurationID = printerConfigurations.configurations.first?.id
                                    }
                                }
                            }
                            Text("队列：\(configuration.queueName)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(configuration.deviceURI)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 4)
                        if configuration.id != printerConfigurations.configurations.last?.id {
                            Divider()
                        }
                    }
                }

                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text(editingConfigurationID == nil ? "新增打印机配置" : "编辑打印机配置")
                        .font(.subheadline.weight(.semibold))
                    TextField("显示名称", text: $configurationDisplayName)
                        .textFieldStyle(.roundedBorder)
                    TextField("队列名称（留空自动生成）", text: $configurationQueueName)
                        .textFieldStyle(.roundedBorder)
                    PrinterAddressFields(input: $configurationAddress)
                    HStack {
                        Button {
                            detectConfigurationAddress()
                        } label: {
                            Label("检测地址", systemImage: "dot.radiowaves.left.and.right")
                        }
                        .disabled(
                            isCheckingConfigurationAddress
                                || configurationAddress.isEmpty
                        )
                        Button(editingConfigurationID == nil ? "保存配置" : "更新配置") {
                            saveConfigurationFromForm()
                        }
                        if editingConfigurationID != nil {
                            Button("取消编辑") { clearConfigurationForm() }
                        }
                    }
                    if let configurationStatus {
                        Text(configurationStatus)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if isCheckingConfigurationAddress {
                        ProgressView("正在检测打印机地址…")
                            .controlSize(.small)
                    }
                    if let configurationError {
                        Text(configurationError)
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                }
            }
            .padding(.vertical, 4)
        } label: {
            Label("我的打印机配置", systemImage: "printer.fill")
                .font(.headline)
        }
    }

    private func beginEditingConfiguration(_ configuration: PrinterConfiguration) {
        editingConfigurationID = configuration.id
        configurationDisplayName = configuration.displayName
        configurationQueueName = configuration.queueName
        configurationAddress = PrinterAddressInput(endpoint: configuration.endpoint)
        configurationPrinterUUID = configuration.printerUUID
        configurationError = nil
        configurationStatus = "正在编辑“\(configuration.displayName)”。保存后将覆盖该配置。"
    }

    private func clearConfigurationForm() {
        editingConfigurationID = nil
        configurationDisplayName = ""
        configurationQueueName = ""
        configurationAddress = PrinterAddressInput()
        configurationPrinterUUID = nil
        configurationError = nil
        configurationStatus = nil
    }

    @MainActor
    private func detectConfigurationAddress() {
        guard !isCheckingConfigurationAddress else { return }

        let endpoint: ManualPrinterEndpoint
        do {
            endpoint = try configurationAddress.endpoint()
        } catch {
            configurationError = error.localizedDescription
            configurationStatus = nil
            return
        }

        isCheckingConfigurationAddress = true
        configurationError = nil
        configurationStatus = "正在检测打印机地址…"

        Task {
            defer { isCheckingConfigurationAddress = false }
            let (state, printerUUID) = await queryPrinter(
                at: endpoint,
                expectedUUID: configurationPrinterUUID
            )
            configurationStatus = state.displayMessage

            guard case .confirmed = state else {
                configurationError = state.guidance
                if case .modelMismatch = state {
                    configurationPrinterUUID = nil
                }
                return
            }

            if let printerUUID {
                configurationPrinterUUID = printerUUID
            }
            if configurationDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                configurationDisplayName = "HP Laser 102w"
            }
        }
    }

    private func saveConfigurationFromForm() {
        configurationError = nil
        configurationStatus = nil
        do {
            let endpoint = try configurationAddress.endpoint()
            let saved = try printerConfigurations.save(
                id: editingConfigurationID,
                displayName: configurationDisplayName,
                queueName: configurationQueueName,
                endpoint: endpoint,
                printerUUID: configurationPrinterUUID
            )
            preflightConfigurationID = saved.id
            installPreflightReport = nil
            installationVerification = nil
            verifiedPrintConfiguration = nil
            installPreflightStatus = "已保存配置，尚未检查"
            clearConfigurationForm()
            configurationStatus = "已保存打印机配置“\(saved.displayName)”。"
        } catch {
            configurationError = error.localizedDescription
        }
    }

    private var removalSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Text("卸载会修改系统，需要本次操作确认，并在 macOS 管理员授权对话框中授权。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button("卸载 HP Laser 102w Driver Manager 组件", role: .destructive) {
                    confirmUninstall()
                }
                .disabled(isRemovingResources || cliWriteInFlight || !cliReadiness.readiness.isReady)

                DisclosureGroup("高级维护") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("仅在需要单独清理本工具安装的过滤器时使用。这不是常规卸载步骤。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        Button("卸载本工具安装的过滤器", role: .destructive) {
                            confirmRemoveInstalledFilter()
                        }
                        .disabled(isRemovingResources || cliWriteInFlight || !cliReadiness.readiness.isReady)
                    }
                    .padding(.top, 6)
                }
                .font(.callout)

                if let removalStatus {
                    Text(removalStatus)
                        .font(.callout)
                        .textSelection(.enabled)
                }
            }
            .padding(.vertical, 4)
        } label: {
            Label("组件维护", systemImage: "wrench.and.screwdriver")
                .font(.headline)
        }
    }


    // MARK: - Diagnostics

    private var diagnosticSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {

                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(diagnosticStatus)
                            .font(.headline)

                        Text("只读检查驱动文件、打印服务和队列，不授予执行权限。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        runDiagnostics()
                    } label: {
                        if isDiagnosing {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在诊断")
                        } else {
                            Label("开始诊断", systemImage: "stethoscope")
                        }
                    }
                    .disabled(isDiagnosing || !cliReadiness.readiness.isReady)
                }

                if let diagnosticError {
                    Divider()

                    Text(diagnosticError)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }

                if let report = diagnosticReport {
                    Divider()

                    HStack {
                        Text("整体结果")
                            .foregroundStyle(.secondary)
                        Spacer()
                        statusLabel(report.overallStatus)
                    }

                    HStack {
                        Text("检查时间")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(report.generatedAt.formatted(
                            date: .numeric,
                            time: .standard
                        ))
                        .foregroundStyle(.secondary)
                    }
                    .font(.callout)

                    diagnosticProblemList(report)

                    HStack {
                        Button {
                            exportDiagnosticReport()
                        } label: {
                            if isExportingDiagnostic {
                                ProgressView()
                                    .controlSize(.small)
                                Text("正在导出")
                            } else {
                                Label("导出诊断报告", systemImage: "square.and.arrow.down")
                            }
                        }
                        .disabled(isExportingDiagnostic)

                        Spacer()

                        if let diagnosticExportStatus {
                            Text(diagnosticExportStatus)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }

                    DisclosureGroup("全部检查项目") {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(report.items) { item in
                                diagnosticItemView(item)
                                if item.id != report.items.last?.id {
                                    Divider()
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                }
            }
            .padding(.vertical, 4)
        } label: {
            Label("系统诊断", systemImage: "checkmark.shield")
                .font(.headline)
        }
    }

    // MARK: - Installation preflight

    private var installPreflightSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(installPreflightStatus)
                            .font(.headline)
                        Text("预检通过仅表示条件满足，不代表已获得执行权限。每次写入都需要单独确认和管理员授权。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        runInstallPreflight()
                    } label: {
                        if isCheckingInstallPreflight {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在检查")
                        } else {
                            Label("检查安装条件", systemImage: "clipboard.magnifyingglass")
                        }
                    }
                    .disabled(
                        isCheckingInstallPreflight
                            || !cliReadiness.readiness.isReady
                            || printerConfigurations.configurations.isEmpty
                    )
                }

                if !cliReadiness.readiness.isReady {
                    Text("请先安装 PKG，使固定 CLI 就绪。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else if printerConfigurations.configurations.isEmpty {
                    Text("请先在“我的打印机配置”中保存目标打印机，再执行安装预检。")
                        .font(.callout)
                        .foregroundStyle(.orange)
                } else if printerConfigurations.configurations.count == 1,
                          let configuration = selectedPrinterConfiguration {
                    InfoRow(
                        title: "使用配置",
                        value: "\(configuration.displayName) · \(configuration.queueName)"
                    )
                } else {
                    Picker(
                        "用于预检的打印机",
                        selection: preflightConfigurationBinding
                    ) {
                        ForEach(printerConfigurations.configurations) { configuration in
                            Text(
                                "\(configuration.displayName) · \(configuration.queueName)"
                            )
                            .tag(Optional(configuration.id))
                        }
                    }
                }

                if let installPreflightError {
                    Divider()

                    Text(installPreflightError)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let report = installPreflightReport {
                    Divider()

                    HStack {
                        Text("整体结果")
                            .foregroundStyle(.secondary)
                        Spacer()
                        installStatusLabel(report.overallStatus)
                    }

                    HStack {
                        Text("允许继续")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(report.canProceed ? "条件满足（仍需确认+管理员授权）" : "暂不可继续")
                            .foregroundStyle(report.canProceed ? .green : .red)
                    }

                    HStack {
                        Text("检查时间")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(report.generatedAt.formatted(
                            date: .numeric,
                            time: .standard
                        ))
                        .foregroundStyle(.secondary)
                    }
                    .font(.callout)

            if let plan = report.plan {
                        Divider()

                        TimelineView(.periodic(from: .now, by: 1)) { timeline in
                            let expired = timeline.date >= plan.expiresAt

                            VStack(alignment: .leading, spacing: 6) {
                        if report.canProceed && !plan.restoresFilterForExistingQueue {
                                    Button(installActionTitle(plan)) {
                                        confirmExecutePlan(plan)
                                    }
                                    .disabled(isSubmittingInstallRequest || expired || cliWriteInFlight)
                        } else if plan.restoresFilterForExistingQueue {
                            Text("此计划的执行入口位于「系统诊断 > 发现问题 > 系统过滤器」，请在对应恢复操作区继续。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                }

                                if expired {
                                    Label(
                                        "此安装计划已过期，请重新执行预检",
                                        systemImage: "clock.badge.exclamationmark"
                                    )
                                    .font(.callout)
                                    .foregroundStyle(.red)
                                }
                            }
                        }
                        
                        if let installExecutionRequestMessage {
                            Text(installExecutionRequestMessage)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let verification = installationVerification {
                            DisclosureGroup("打印配置核验 · \(installStatusText(verification.overallStatus))") {
                                ForEach(verification.items) { item in
                                    HStack(alignment: .top) {
                                        Text(item.title)
                                        Spacer()
                                        Text(item.summary)
                                            .foregroundStyle(installStatusColor(item.status))
                                    }
                                    .font(.callout)
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("安装计划")
                                .font(.subheadline.weight(.semibold))

                            Text(plan.summary)
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)

                            DisclosureGroup("计划详情") {
                                VStack(alignment: .leading, spacing: 10) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        InfoRow(title: "计划 ID", value: plan.id.uuidString)
                                        InfoRow(title: "驱动标识", value: plan.driverID)
                                        if let configuration = plan.printerConfiguration {
                                            InfoRow(title: "打印机", value: configuration.displayName)
                                            InfoRow(title: "系统队列", value: configuration.queueName)
                                            InfoRow(title: "设备 URI", value: configuration.deviceURI)
                                        }
                                        InfoRow(title: "创建时间", value: plan.createdAt.formatted(date: .numeric, time: .standard))
                                    }
                                    .font(.callout)
                                    .textSelection(.enabled)

                                    HStack {
                                        Text("风险等级")
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Text(installRiskText(plan.riskLevel))
                                            .foregroundStyle(installRiskColor(plan.riskLevel))
                                    }
                                    .font(.callout)

                                    TimelineView(.periodic(from: .now, by: 1)) { timeline in
                                        let expired = timeline.date >= plan.expiresAt
                                        HStack {
                                            Text("计划有效期")
                                                .foregroundStyle(.secondary)
                                            Spacer()
                                            Text(expired
                                                 ? "已过期 · \(plan.expiresAt.formatted(date: .numeric, time: .standard))"
                                                 : plan.expiresAt.formatted(date: .numeric, time: .standard))
                                                .foregroundStyle(expired ? .red : .secondary)
                                        }
                                        .font(.callout)
                                    }

                                    ForEach(plan.actions) { action in
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(action.title)
                                                .font(.callout.weight(.medium))
                                            HStack(spacing: 6) {
                                                Text(installActionKindText(action.kind))
                                                    .font(.callout.weight(.medium))
                                                    .foregroundStyle(.secondary)
                                                Spacer()
                                                if action.requiresBackup {
                                                    Label("需要备份", systemImage: "archivebox")
                                                        .font(.callout)
                                                        .foregroundStyle(.orange)
                                                }
                                            }
                                            Text(action.details)
                                                .font(.callout)
                                                .foregroundStyle(.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                            if let queue = action.queueConfiguration {
                                                VStack(alignment: .leading, spacing: 4) {
                                                    InfoRow(title: "队列名称", value: queue.queueName)
                                                    InfoRow(title: "显示名称", value: queue.displayName)
                                                    InfoRow(title: "设备 URI", value: queue.deviceURI)
                                                    if let ppdPath = queue.ppdSourcePath {
                                                        InfoRow(title: "PPD 来源", value: ppdPath)
                                                    }
                                                    if let filterPath = queue.cupsFilterPath {
                                                        InfoRow(title: "过滤器", value: filterPath)
                                                    }
                                                }
                                                .font(.callout)
                                            }
                                            if let targetPath = action.targetPath {
                                                Text("目标：\(targetPath)")
                                                    .font(.system(.callout, design: .monospaced))
                                                    .foregroundStyle(.secondary)
                                                    .textSelection(.enabled)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.vertical, 4)
                                        if action.id != plan.actions.last?.id {
                                            Divider()
                                        }
                                    }
                                }
                                .padding(.top, 6)
                            }
                        }
                    }

                    Divider()

                    if !report.canProceed {
                        ForEach(report.items.filter { $0.status == .blocked || $0.status == .failed }) { item in
                            installPreflightItemView(item)
                        }
                    }

                    DisclosureGroup("全部检查项目") {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(report.items) { item in
                                installPreflightItemView(item)
                                if item.id != report.items.last?.id {
                                    Divider()
                                }
                            }
                        }
                        .padding(.top, 6)
                    }
                }
            }
            .padding(.vertical, 4)
        } label: {
            Label("安装前检查", systemImage: "clipboard.checkmark")
                .font(.headline)
        }
    }

    // MARK: - Write confirmations

    private func confirmRestoreMissingPPD(_ configuration: PrinterConfiguration) {
        pendingCLIWrite = PendingCLIWrite(
            title: "恢复打印机描述文件",
            message: "将通过管理员授权调用固定 CLI 为队列「\(configuration.queueName)」恢复本工具安装的打印机描述文件。此操作会修改系统文件。是否继续？",
            confirmLabel: "恢复 PPD"
        ) {
            await self.performRestoreMissingPPD(configuration)
        }
    }

    private func performRestoreMissingPPD(_ configuration: PrinterConfiguration) async {
        guard !isRestoringPPD, selectedPrinterConfiguration?.changeToken == configuration.changeToken else { return }
        isRestoringPPD = true
        diagnosticStatus = "正在请求管理员授权并恢复 PPD…"
        defer { isRestoringPPD = false }
        do {
            _ = try await cliService.runRestorePPD(
                configuration: InstallConfigurationSnapshot(configuration: configuration),
                resourceRoot: nil,
                explicitUserAuthorization: true
            )
            refreshCUPSQueues()
            runDiagnostics()
        } catch {
            diagnosticStatus = "恢复未完成"
            diagnosticError = error.localizedDescription
            recordDiagnosticFailure("ppdRestoreFailed")
        }
    }

    private func installActionTitle(_ plan: InstallPlan) -> String {
        if plan.upgradesFilterForExistingQueue { return "升级打印过滤器" }
        if plan.restoresFilterForExistingQueue { return "恢复打印过滤器" }
        if plan.installsFilterAndCreatesQueue { return "安装驱动并创建队列" }
        return "执行打印队列配置"
    }

    private func confirmExecutePlan(_ plan: InstallPlan) {
        guard let configuration = selectedPrinterConfiguration else { return }
        guard plan.matches(configuration: detectionConfiguration(configuration)) else {
            installExecutionRequestMessage = "打印机配置已在预检后变化，请重新检查安装条件。"
            return
        }
        let actionTitle = installActionTitle(plan)
        let affectedQueues = installPreflightReport?.items.first(where: { $0.id == "driver.filter.dependents" })?.actual
        let actionSummary = plan.actions.map { action in
            [action.title, action.targetPath].compactMap { $0 }.joined(separator: "\n")
        }.joined(separator: "\n")
        var message = "将通过管理员授权调用固定 CLI 执行“\(actionTitle)”。预检结果不代表已授权；CLI 会在 root 进程内重新校验状态。"
        message += "\n\n" + actionSummary
        if let queue = plan.printerConfiguration?.queueName, !queue.isEmpty {
            message += "\n队列：\(queue)"
        }
        if let affectedQueues, !affectedQueues.isEmpty {
            message += "\n使用该过滤器的现有队列：\(affectedQueues)"
        }
        pendingCLIWrite = PendingCLIWrite(
            title: actionTitle,
            message: message,
            confirmLabel: actionTitle
        ) {
            await self.performPlanExecution(plan: plan, configuration: configuration)
        }
    }

    private func performPlanExecution(
        plan: InstallPlan,
        configuration: PrinterConfiguration
    ) async {
        guard !isSubmittingInstallRequest else { return }
        isSubmittingInstallRequest = true
        cliWriteInFlight = true
        installExecutionRequestMessage = "正在重新核对打印机连接与安装条件…"
        defer {
            isSubmittingInstallRequest = false
            cliWriteInFlight = false
        }
        do {
            guard let currentConfiguration = printerConfigurations.configuration(id: configuration.id),
                  selectedPrinterConfiguration?.id == configuration.id else {
                throw InstallExecutionSnapshotError.configurationChanged
            }

            let snapshot = await checkPrinterConnection(currentConfiguration)
            guard selectedPrinterConfiguration?.changeToken == currentConfiguration.changeToken else {
                throw InstallExecutionSnapshotError.configurationChanged
            }
            try InstallExecutionSnapshotGuard.validate(plan: plan, snapshot: snapshot)

            installExecutionRequestMessage = "正在请求管理员授权并执行…"
            let envelope: HP102WCTLResponseEnvelope
            if plan.upgradesFilterForExistingQueue {
                envelope = try await cliService.runUpgradeFilter(configuration: snapshot, resourceRoot: nil, explicitUserAuthorization: true)
            } else if plan.restoresFilterForExistingQueue {
                envelope = try await cliService.runRepairFilter(configuration: snapshot, resourceRoot: nil, explicitUserAuthorization: true)
            } else if plan.installsFilterAndCreatesQueue || plan.keepsFilterForQueueConfiguration {
                envelope = try await cliService.runApplyInstall(configuration: snapshot, resourceRoot: nil, explicitUserAuthorization: true)
            } else {
                throw HP102WCTLExecutionError.commandFailed(command: "apply-install", exitCode: -1, message: "不支持的计划类型，请重新预检。")
            }
            installExecutionRequestMessage = envelope.message
            // 核验报告的日期是 ISO 8601；必须走与只读报告相同的解码入口，
            // 并让解码失败在界面上可见，避免再次出现“安装成功但核验区域消失”。
            do {
                let verification = try HP102WCTLClientService.decodeReport(
                    PostInstallVerificationReport.self,
                    from: envelope
                )
                installationVerification = verification
                verifiedPrintConfiguration = verification.succeeded ? snapshot : nil
            } catch {
                installationVerification = nil
                verifiedPrintConfiguration = nil
                installExecutionRequestMessage = "\(envelope.message)\n安装后核验报告无法解析：\(error.localizedDescription)"
                recordDiagnosticFailure("postInstallVerificationDecodeFailed")
            }
            refreshCUPSQueues()
            if diagnosticReport != nil { runDiagnostics() }
        } catch let error as InstallExecutionSnapshotError {
            installExecutionRequestMessage = "执行已停止：\(error.localizedDescription)"
            recordDiagnosticFailure("installationPreflightChanged")
        } catch {
            installExecutionRequestMessage = "执行失败：\(error.localizedDescription)"
            recordDiagnosticFailure("installationFailed")
        }
    }

    private func installActionKindText(_ kind: InstallActionKind) -> String {
        switch kind {
        case .installFilter:
            return "安装过滤器"
        case .replaceFilter:
            return "替换现有过滤器"
        case .keepExistingFilter:
            return "保留现有过滤器"
        case .createQueue:
            return "创建打印队列"
        case .preserveExistingQueue:
            return "保留现有打印队列"
        case .manualReview:
            return "需要人工处理"
        }
    }

    // MARK: - CLI read-only operations

    @MainActor
    private func runDiagnostics() {
        guard !isDiagnosing else { return }
        guard cliReadiness.readiness.isReady else {
            diagnosticStatus = "固定 CLI 未就绪"
            diagnosticError = cliReadiness.readiness.message
            return
        }

        isDiagnosing = true
        diagnosticStatus = "正在通过固定 CLI 执行只读检查…"
        diagnosticError = nil
        diagnosticReport = nil
        diagnosedConfigurationToken = nil
        let configuration = selectedPrinterConfiguration

        Task {
            defer { isDiagnosing = false }
            do {
                let detection: InstallConfigurationSnapshot?
                if let configuration {
                    detection = await checkPrinterConnection(configuration)
                } else {
                    detection = nil
                }
                let report = try await cliService.runDiagnose(
                    configuration: detection ?? fallbackConfigurationForDiagnostics(configuration),
                    resourceRoot: nil
                )
                guard selectedPrinterConfiguration?.changeToken == configuration?.changeToken else {
                    diagnosticStatus = "打印机配置已变化，请重新诊断"
                    return
                }
                diagnosedConfigurationToken = configuration?.changeToken
                diagnosticReport = report
                diagnosticStatus = "诊断完成：\(statusText(report.overallStatus))"
            } catch {
                diagnosticStatus = "诊断失败"
                diagnosticError = error.localizedDescription
                recordDiagnosticFailure("diagnosticFailed")
            }
        }
    }

    private func fallbackConfigurationForDiagnostics(_ configuration: PrinterConfiguration?) -> InstallConfigurationSnapshot {
        if let configuration {
            return InstallConfigurationSnapshot(configuration: configuration)
        }
        // The diagnose command requires a snapshot even when the UI has no selection.
        // Prefer a saved configuration, then fall back to an explicit no-selection snapshot.
        if let first = printerConfigurations.configurations.first {
            return InstallConfigurationSnapshot(configuration: first)
        }
        return InstallConfigurationSnapshot(
            id: UUID(),
            displayName: "未选择打印机",
            queueName: "HP_Laser_102w",
            deviceURI: "ipp://127.0.0.1/ipp/print",
            changeToken: "no-selection",
            connectionState: nil,
            printerUUID: nil
        )
    }

    @MainActor
    private func runInstallPreflight(repairMissingQueue: Bool = false, repairMissingFilter: Bool = false) {
        guard !isCheckingInstallPreflight, !isSubmittingInstallRequest else { return }
        guard cliReadiness.readiness.isReady else {
            installPreflightStatus = "固定 CLI 未就绪"
            installPreflightError = cliReadiness.readiness.message
            return
        }

        guard let configuration = selectedPrinterConfiguration else {
            installPreflightStatus = "尚未选择打印机"
            installPreflightError = "请先在“我的打印机配置”中保存目标打印机，再执行安装预检。"
            return
        }

        isCheckingInstallPreflight = true
        installPreflightStatus = "正在通过固定 CLI 检查安装条件…"
        installPreflightError = nil
        installPreflightReport = nil
        installExecutionRequestMessage = nil
        installationVerification = nil
        verifiedPrintConfiguration = nil

        Task {
            do {
                let detection = await checkPrinterConnection(configuration)
                let report = try await cliService.runPreflight(
                    configuration: detection,
                    resourceRoot: nil
                )

                guard selectedPrinterConfiguration?.changeToken == configuration.changeToken else {
                    installPreflightStatus = "打印机配置已变化，请重新检查"
                    isCheckingInstallPreflight = false
                    return
                }
                if repairMissingQueue || repairMissingFilter {
                    guard let plan = report.plan,
                          repairMissingFilter ? plan.installsMissingFilter :
                              plan.keepsFilterForQueueConfiguration && plan.actions.contains(where: { $0.kind == .createQueue }) else {
                        installPreflightReport = InstallPreflightReport(
                            generatedAt: report.generatedAt, overallStatus: report.overallStatus,
                            canProceed: false, items: report.items, plan: nil
                        )
                        installPreflightStatus = "无法生成恢复计划，请查看检查结果"
                        refreshCUPSQueues()
                        isCheckingInstallPreflight = false
                        return
                    }
                }
                installPreflightReport = report
                refreshCUPSQueues()
                installPreflightStatus = report.canProceed
                    ? "检查完成：可以生成安装计划（仍需分别确认并授权每次写入）"
                    : "检查完成：暂不可继续"
                if repairMissingQueue || repairMissingFilter {
                    installPreflightStatus = "已生成恢复计划，请查看安装前检查"
                }
                if repairMissingFilter {
                    installPreflightStatus = "已生成过滤器恢复计划，请在“系统诊断 > 发现问题”中执行"
                }
            } catch {
                installPreflightStatus = "预检查失败"
                installPreflightError = error.localizedDescription
                recordDiagnosticFailure("preflightFailed")
            }
            isCheckingInstallPreflight = false
        }
    }

    private func confirmRemoveInstalledFilter() {
        pendingCLIWrite = PendingCLIWrite(
            title: "卸载过滤器",
            message: "将通过 macOS 管理员授权调用固定 CLI 卸载本工具安装的 rastertoqpdl。若存在受管队列或依赖关系，CLI 可能拒绝或返回警告。是否继续？",
            confirmLabel: "继续卸载"
        ) {
            await self.performRemoveFilter()
        }
    }

    private func performRemoveFilter() async {
        guard cliReadiness.readiness.isReady else {
            removalStatus = cliReadiness.readiness.message
            return
        }
        isRemovingResources = true
        defer { isRemovingResources = false }
        do {
            let env = try await cliService.runRemoveFilter(explicitUserAuthorization: true)
            removalStatus = "过滤器卸载操作完成：\(env.message)"
            runDiagnostics()
        } catch {
            removalStatus = "卸载过滤器失败：\(error.localizedDescription)"
            recordDiagnosticFailure("filterRemovalFailed")
        }
    }

    private func confirmRemoveManagedQueue(_ name: String) {
        pendingCLIWrite = PendingCLIWrite(
            title: "移除受管队列",
            message: "将通过管理员授权调用固定 CLI 移除受管打印队列「\(name)」。此操作会修改系统打印配置。是否继续？",
            confirmLabel: "移除队列"
        ) {
            await self.performRemoveManagedQueue(name)
        }
    }

    private func performRemoveManagedQueue(_ name: String) async {
        isRemovingResources = true
        defer {
            isRemovingResources = false
            refreshCUPSQueues()
        }
        do {
            _ = try await cliService.runRemoveQueue(queueName: name, explicitUserAuthorization: true)
            if let configuration = printerConfigurations.configurations.first(where: { $0.queueName == name }) {
                printerConfigurations.remove(id: configuration.id)
            }
            removalStatus = "已移除队列 \(name)。"
        } catch {
            removalStatus = error.localizedDescription
            recordDiagnosticFailure("queueRemovalFailed")
        }
    }

    private func confirmRepairQueueState(_ name: String, operation: QueueStateRepair) {
        pendingCLIWrite = PendingCLIWrite(
            title: "修复队列状态",
            message: "将通过管理员授权调用固定 CLI 对「\(name)」执行“\(operation.title)”。此操作会修改系统打印队列状态。是否继续？",
            confirmLabel: operation.title
        ) {
            await self.performRepairQueueState(name, operation: operation)
        }
    }

    private func performRepairQueueState(_ name: String, operation: QueueStateRepair) async {
        guard !isRepairingQueue else { return }
        isRepairingQueue = true
        queueRepairStatus = "正在请求管理员授权并修复 \(name)…"
        defer {
            isRepairingQueue = false
            refreshCUPSQueues()
        }
        do {
            _ = try await cliService.runRepairQueueState(queueName: name, operation: operation, explicitUserAuthorization: true)
            queueRepairStatus = "\(name) 已\(operation.title)。"
        } catch {
            queueRepairStatus = error.localizedDescription
            recordDiagnosticFailure("queueStateRepairFailed")
        }
    }

    private func confirmUninstall() {
        pendingCLIWrite = PendingCLIWrite(
            title: "卸载组件",
            message: "将通过管理员授权调用固定 CLI 卸载受管组件（受管队列、受管过滤器及安装目录内的相关内容）。不会删除 /Applications 中的 App，也不会删除用户偏好设置，也不会执行 pkgutil --forget。若存在警告，结果会显示在界面中。是否继续？",
            confirmLabel: "开始卸载"
        ) {
            await self.performUninstall()
        }
    }

    private func performUninstall() async {
        guard cliReadiness.readiness.isReady else {
            removalStatus = cliReadiness.readiness.message
            return
        }
        isRemovingResources = true
        defer { isRemovingResources = false }
        do {
            let env = try await cliService.runUninstall(explicitUserAuthorization: true)
            var msg = "卸载完成：\(env.message)"
            if let warnings = env.data?["warnings"]?.arrayValue, !warnings.isEmpty {
                let w = warnings.compactMap { $0.stringValue }.joined(separator: "\n- ")
                msg += "\n警告：\n- " + w
            } else if env.data?["cliRemovalDeferred"]?.boolValue == true {
                msg += "\nCLI 与空的安装目录会自动清理，不需要终端操作。"
            }
            removalStatus = msg
            refreshCUPSQueues()
        } catch {
            removalStatus = "卸载失败：\(error.localizedDescription)"
            recordDiagnosticFailure("uninstallFailed")
        }
    }


    private func installPreflightItemView(
        _ item: InstallPreflightItem
    ) -> some View {
        let guidance = installPreflightGuidance(for: item)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.title)
                    .font(.callout.weight(.medium))

                Spacer(minLength: 8)

                installStatusLabel(item.status)
            }

            Text(item.summary)
                .font(.callout)
                .foregroundStyle(.primary)

            if !item.details.isEmpty {
                Text(item.details)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if item.expected != nil || item.actual != nil {
                VStack(alignment: .leading, spacing: 3) {
                    if let expected = item.expected {
                        Text("预期：\(expected)")
                    }
                    if let actual = item.actual {
                        Text("实际：\(actual)")
                    }
                }
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            }

            if let guidance {
                VStack(alignment: .leading, spacing: 5) {
                    Text("影响：\(guidance.impact)")
                    Text("建议：\(guidance.recommendation)")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
    }

    private func installPreflightGuidance(
        for item: InstallPreflightItem
    ) -> (impact: String, recommendation: String)? {
        switch item.status {
        case .passed, .info:
            return nil
        case .warning, .failed, .blocked, .unableToCheck:
            break
        }

        switch item.id {
        case "helper.root":
            return (
                "只读预检不需要 root 权限；非 root 状态不会阻断安装计划生成。",
                "后续写入阶段会通过 macOS 授权调用固定 CLI，并重新检测当前状态。不要在终端手动执行或绕过系统授权。"
            )

        case "resources.location":
            return (
                "无法定位驱动资源，后续清单、过滤器和 PPD 校验均无法可靠进行。",
                "确认 PKG 已将资源安装到 /Library/Printers/HP-Laser-102w/Drivers/HP-Laser-102w；开发模式下确认 App 包内 Resources/Drivers/HP-Laser-102w 资源完整。重新构建或重新部署后再检查。"
            )

        case "manifest.decode", "manifest.identity":
            return (
                "驱动清单缺失、无法解码或身份校验不通过，无法确认资源路径和可信哈希。",
                "核对 manifest.json 与当前产品构建配置；修复并重新构建资源包后再运行预检。"
            )

        case "system.macos":
            return (
                "当前 macOS 版本不满足驱动声明的最低系统要求，继续安装可能产生兼容性问题。",
                "先确认驱动支持的 macOS 版本范围；不要通过修改版本检测结果强行继续。"
            )

        case "embedded.filter":
            return (
                "内嵌过滤器无法通过文件类型或可信 SHA256 校验，不能作为可靠安装来源。",
                "检查构建产物及资源打包过程，恢复与编译期可信哈希一致的过滤器后重新预检。"
            )

        case "embedded.filter.architecture":
            return (
                "无法确认内嵌过滤器是可供当前 Apple Silicon 环境使用的 Mach-O arm64 文件。",
                "检查过滤器构建架构和文件类型；确认 arm64 产物正确后重新打包。"
            )

        case "embedded.ppd":
            return (
                "内嵌 PPD 缺失或完整性校验失败，后续配置打印队列时可能缺少可信配置来源。",
                "检查 PPD 资源文件及其编译期可信 SHA256；修复资源包后重新预检。"
            )

        case "target.directory":
            return (
                "目标目录链未通过安全检查，无法确认安装路径及其父目录均符合预期。",
                "检查目标目录是否存在、是否为真实目录以及路径组件是否包含符号链接；不要因此放宽路径校验。"
            )

        case "target.filter":
            return (
                "现有目标过滤器的状态未达到可安全生成安装计划的条件，可能涉及文件缺失、内容差异或身份检查异常。",
                "结合实际状态和 SHA256 核对目标文件；若文件身份或内容无法确认，先停止后续操作，不要手动覆盖系统文件。"
            )

        case "cups.scheduler":
            return (
                "无法确认 CUPS 调度服务正常响应，后续打印队列状态可能无法可靠检查。",
                "检查 CUPS 服务状态及 lpstat 命令是否可正常执行，恢复后重新运行预检。"
            )

        case "cups.queue":
            return (
                "无法可靠判断正式打印队列是否存在，安装计划可能无法正确评估现有队列的保留要求。",
                "检查 lpstat 对目标队列的查询结果；确认队列状态后重新预检，不要仅凭查询失败就删除或重建队列。"
            )

        case "install.plan.registry":
            return (
                "固定 CLI 未能生成本次安装计划，因此当前没有可继续执行的有效计划。",
                "检查固定 CLI 的计划生成错误信息；问题解决后重新执行预检，生成新的计划。"
            )

        default:
            switch item.status {
            case .warning:
                return (
                    "该检查项存在警告，可能影响安装准备或对现有系统状态的判断。",
                    "结合实际值和检查详情确认原因；未确认前不要继续进行系统修改。"
                )
            case .failed:
                return (
                    "该检查项未通过，相关前置条件尚未得到确认。",
                    "先修复检查失败的原因，再重新运行完整预检。"
                )
            case .blocked:
                return (
                    "安全条件不满足，当前流程应停止在预检阶段。",
                    "解决阻止项后重新预检，不要绕过安全检查。"
                )
            case .unableToCheck:
                return (
                    "检查未能取得可靠结果，不能将未知状态视为通过。",
                    "排除检查命令、权限或系统服务问题后重新检查。"
                )
            case .passed, .info:
                return nil
            }
        }
    }

    private func installStatusLabel(
        _ status: InstallCheckStatus
    ) -> some View {
        Text(installStatusText(status))
            .font(.callout.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(installStatusColor(status).opacity(0.12))
            .foregroundStyle(installStatusColor(status))
            .clipShape(Capsule())
    }

    private func installStatusText(
        _ status: InstallCheckStatus
    ) -> String {
        switch status {
        case .passed: return "通过"
        case .info: return "提示"
        case .warning: return "警告"
        case .failed: return "失败"
        case .blocked: return "阻止"
        case .unableToCheck: return "无法检查"
        }
    }

    private func installStatusColor(
        _ status: InstallCheckStatus
    ) -> Color {
        switch status {
        case .passed: return .green
        case .info: return .secondary
        case .warning: return .orange
        case .failed, .blocked: return .red
        case .unableToCheck: return .secondary
        }
    }

    private func installRiskText(
        _ risk: InstallRiskLevel
    ) -> String {
        switch risk {
        case .low: return "低"
        case .moderate: return "中"
        case .high: return "高"
        }
    }

    private func installRiskColor(
        _ risk: InstallRiskLevel
    ) -> Color {
        switch risk {
        case .low: return .green
        case .moderate: return .orange
        case .high: return .red
        }
    }

    private func diagnosticItemView(_ item: DiagnosticItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.title)
                    .font(.callout.weight(.medium))

                Spacer(minLength: 8)

                statusLabel(item.status)
            }

            Text(item.summary)
                .font(.callout)
                .foregroundStyle(.primary)

            if !item.details.isEmpty {
                Text(item.details)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let impact = item.impact {
                VStack(alignment: .leading, spacing: 3) {
                    Text("影响说明")
                        .fontWeight(.medium)
                    Text(impact)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if let recommendation = item.recommendation {
                VStack(alignment: .leading, spacing: 3) {
                    Text("建议操作")
                        .fontWeight(.medium)
                    Text(recommendation)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if item.expected != nil || item.actual != nil {
                VStack(alignment: .leading, spacing: 3) {
                    if let expected = item.expected {
                        Text("预期：\(expected)")
                    }
                    if let actual = item.actual {
                        Text("实际：\(actual)")
                    }
                }
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func diagnosticProblemList(_ report: DiagnosticReport) -> some View {
        let problems = report.items.filter { $0.status != .normal }

        Divider()

        Text(problems.isEmpty ? "未发现问题" : "发现问题")
            .font(.subheadline.weight(.semibold))

        if problems.isEmpty {
            Text("所有检查项目均正常。")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(problems) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(item.title)
                                .font(.callout.weight(.semibold))
                            Spacer(minLength: 8)
                            statusLabel(item.status)
                        }
                        Text(item.summary)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        diagnosticAction(for: item, report: report)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, item.id == "system.filter.exists" ? 12 : 0)
                    .padding(.vertical, item.id == "system.filter.exists" ? 10 : 2)
                    .background(
                        item.id == "system.filter.exists"
                            ? Color.orange.opacity(0.08)
                            : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                    .overlay {
                        if item.id == "system.filter.exists" {
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.orange.opacity(0.45), lineWidth: 1)
                        }
                    }

                    if item.id != problems.last?.id {
                        Divider()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func diagnosticAction(
        for item: DiagnosticItem,
        report: DiagnosticReport
    ) -> some View {
        switch item.id {
        case "cups.scheduler":
            if item.status != .normal {
                Button("打开打印机与扫描仪设置", action: openPrintersAndScanners)
            }

        case "cups.queue.exists":
            if item.status == .notInstalled {
                if diagnosedConfigurationToken != selectedPrinterConfiguration?.changeToken {
                    Text("当前配置已变化，请重新诊断后再尝试恢复。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Button("检查并准备恢复队列") {
                        runInstallPreflight(repairMissingQueue: true)
                    }
                    .disabled(isCheckingInstallPreflight || isSubmittingInstallRequest)
                }
            } else if item.status == .warning {
                Button("打开打印机与扫描仪设置", action: openPrintersAndScanners)
            }

        case "system.filter.exists":
            if item.status == .notInstalled {
                filterRepairAction()
            }

        case "cups.queue.device":
            if item.status != .normal {
                Button("重新发现打印机") { printerDiscovery.startScan() }
                    .disabled(printerDiscovery.isScanning)
            }

        case "system.ppd.exists":
            if item.status == .notInstalled {
                if diagnosedConfigurationToken != selectedPrinterConfiguration?.changeToken {
                    Text("当前配置已变化，请重新诊断后再尝试恢复。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else if report.canRestoreMissingPPD == true,
                          let configuration = selectedPrinterConfiguration {
                    Button("恢复打印机描述文件") {
                        confirmRestoreMissingPPD(configuration)
                    }
                    .disabled(isRestoringPPD || isDiagnosing || cliWriteInFlight)
                } else {
                    Button("打开打印机与扫描仪设置", action: openPrintersAndScanners)
                }
            } else if item.status == .warning || item.status == .abnormal {
                Button("打开打印机与扫描仪设置", action: openPrintersAndScanners)
            }

        case _ where item.id.hasPrefix("system.ppd."):
            if item.status == .notInstalled || item.status == .warning || item.status == .abnormal {
                Button("打开打印机与扫描仪设置", action: openPrintersAndScanners)
            }

        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func filterRepairAction() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label("过滤器恢复操作区", systemImage: "wrench.and.screwdriver.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)

                Spacer(minLength: 8)

                Text("所在位置：系统诊断 > 发现问题 > 系统过滤器")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            Label("恢复系统打印过滤器", systemImage: "arrow.counterclockwise.circle")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.orange)

            Text("恢复目标：/usr/local/libexec/cups/filter/rastertoqpdl")
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            Text("只写回 App 内嵌且校验通过的过滤器；现有打印队列和 PPD 保持不变。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if diagnosedConfigurationToken != selectedPrinterConfiguration?.changeToken {
                Text("当前配置已变化，请重新诊断后再尝试恢复。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if let plan = installPreflightReport?.plan,
                      installPreflightReport?.canProceed == true,
                      plan.restoresFilterForExistingQueue {
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    let expired = timeline.date >= plan.expiresAt

                    VStack(alignment: .leading, spacing: 6) {
                        Button("恢复打印过滤器") {
                            confirmExecutePlan(plan)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isSubmittingInstallRequest || expired || cliWriteInFlight)

                        if expired {
                            Label(
                                "恢复计划已过期，请重新准备",
                                systemImage: "clock.badge.exclamationmark"
                            )
                            .font(.callout)
                            .foregroundStyle(.red)
                        }
                    }
                }

                if let message = installExecutionRequestMessage {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                HStack(alignment: .center, spacing: 10) {
                    Button("检查并准备恢复过滤器") {
                        runInstallPreflight(repairMissingFilter: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isCheckingInstallPreflight || isSubmittingInstallRequest)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("下一步就在本卡片内")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text("准备完成后，执行按钮会出现在同一位置。只需确认一次。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if isCheckingInstallPreflight {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在准备恢复计划…")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            } else if let installPreflightError,
                      !installPreflightError.isEmpty {
                Text(installPreflightError)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(
            Color.orange.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.orange.opacity(0.45), lineWidth: 1)
        }
    }

    @ViewBuilder
    private func statusLabel(_ status: DiagnosticStatus) -> some View {
        Text(statusText(status))
            .font(.callout.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(statusColor(status).opacity(0.12))
            .foregroundStyle(statusColor(status))
            .clipShape(Capsule())
    }

    private func statusText(_ status: DiagnosticStatus) -> String {
        switch status {
        case .normal: return "正常"
        case .warning: return "警告"
        case .abnormal: return "异常"
        case .notInstalled: return "未安装"
        case .unableToCheck: return "无法检查"
        }
    }

    private func statusColor(_ status: DiagnosticStatus) -> Color {
        switch status {
        case .normal: return .green
        case .warning: return .orange
        case .abnormal: return .red
        case .notInstalled: return .secondary
        case .unableToCheck: return .secondary
        }
    }

    private var selectedPrinterConfiguration: PrinterConfiguration? {
        if let preflightConfigurationID,
           let configuration = printerConfigurations.configurations.first(
                where: { $0.id == preflightConfigurationID }
           ) {
            return configuration
        }

        return printerConfigurations.configurations.first
    }

    private var preflightConfigurationBinding: Binding<UUID?> {
        Binding(
            get: { selectedPrinterConfiguration?.id },
            set: { preflightConfigurationID = $0 }
        )
    }

    private func queryPrinter(
        at endpoint: ManualPrinterEndpoint, expectedUUID: UUID?, requiresMatchingUUID: Bool = false
    ) async -> (PrinterConnectionState, UUID?) {
        do {
            let attributes = try await IPPPrinterClient.query(
                hostName: endpoint.hostName, port: endpoint.port,
                resourcePath: endpoint.resourcePath, isSecure: endpoint.isSecure
            )
            guard let model = attributes.makeAndModel?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !model.isEmpty else { return (.modelMissing, nil) }
            guard IPPProtocolCodec.isTargetModel(model) else { return (.modelMismatch(model), nil) }
            if let expectedUUID {
                if let reportedUUID = attributes.printerUUID, reportedUUID != expectedUUID {
                    return (.responseAbnormal("当前地址响应的是另一台 HP Laser 102w"), nil)
                }
                if requiresMatchingUUID, attributes.printerUUID == nil {
                    return (.responseAbnormal("新地址未返回设备标识，无法确认是原打印机"), nil)
                }
            }
            return (.confirmed(model), attributes.printerUUID)
        } catch {
            return (IPPProtocolCodec.connectionState(for: error, port: endpoint.port), nil)
        }
    }

    private func checkPrinterConnection(_ configuration: PrinterConfiguration) async -> InstallConfigurationSnapshot {
        let (connection, printerUUID) = await queryPrinter(at: configuration.endpoint, expectedUUID: configuration.printerUUID)
        if let printerUUID {
            printerConfigurations.rememberPrinterUUID(printerUUID, for: configuration)
        }
        let current = printerConfigurations.configuration(id: configuration.id)
        return InstallConfigurationSnapshot(
            configuration: current?.changeToken == configuration.changeToken ? current ?? configuration : configuration,
            connectionState: connection
        )
    }

    @MainActor
    private func exportDiagnosticReport() {
        guard let report = diagnosticReport,
              !isExportingDiagnostic else {
            return
        }

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let reportData = try encoder.encode(report.forExport())

            guard var exportObject = try JSONSerialization.jsonObject(
                with: reportData
            ) as? [String: Any] else {
                throw NSError(
                    domain: "DiagnosticExport",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "诊断报告 JSON 结构无效"]
                )
            }

            let appVersion = Bundle.main.object(
                forInfoDictionaryKey: "CFBundleShortVersionString"
            ) as? String ?? "未知"

            let buildNumber = Bundle.main.object(
                forInfoDictionaryKey: "CFBundleVersion"
            ) as? String ?? "未知"

            let appName = Bundle.main.object(
                forInfoDictionaryKey: "CFBundleName"
            ) as? String ?? ProductIdentity.productName

            let osVersion = ProcessInfo.processInfo.operatingSystemVersion

            #if arch(arm64)
            let architecture = "arm64"
            #elseif arch(x86_64)
            let architecture = "x86_64"
            #else
            let architecture = "unknown"
            #endif

            let exportTime = ISO8601DateFormatter().string(from: Date())

            exportObject["schemaVersion"] = 1
            exportObject["exportedAt"] = exportTime
            exportObject["recentErrors"] = recentDiagnosticFailures
            exportObject["application"] = [
                "name": appName,
                "bundleIdentifier": Bundle.main.bundleIdentifier ?? "未知",
                "version": appVersion,
                "buildNumber": buildNumber
            ]
            exportObject["environment"] = [
                "operatingSystem": "macOS",
                "operatingSystemVersion": ProcessInfo.processInfo.operatingSystemVersionString,
                "versionMajor": osVersion.majorVersion,
                "versionMinor": osVersion.minorVersion,
                "versionPatch": osVersion.patchVersion,
                "architecture": architecture
            ]

            let data = try JSONSerialization.data(
                withJSONObject: exportObject,
                options: [.prettyPrinted, .sortedKeys]
            )

            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = "yyyyMMdd-HHmmss"

            let panel = NSSavePanel()
            panel.title = "导出 HP Laser 102w 诊断报告"
            panel.nameFieldStringValue =
                "HP-Laser-102w-Diagnostics-\(formatter.string(from: Date())).json"
            panel.allowedContentTypes = [.json]
            panel.canCreateDirectories = true
            panel.isExtensionHidden = false

            isExportingDiagnostic = true
            panel.begin { response in
                defer {
                    isExportingDiagnostic = false
                }

                guard response == .OK, let url = panel.url else {
                    diagnosticExportStatus = "已取消导出"
                    return
                }

                do {
                    try data.write(to: url, options: .atomic)
                    diagnosticExportStatus = "已导出：\(url.lastPathComponent)"
                } catch {
                    diagnosticExportStatus = "导出失败：\(error.localizedDescription)"
                }
            }
        } catch {
            diagnosticExportStatus = "生成 JSON 失败：\(error.localizedDescription)"
        }
    }

    private func recordDiagnosticFailure(_ code: String) {
        recentDiagnosticFailures.append([
            "code": code, "date": ISO8601DateFormatter().string(from: Date())
        ])
        recentDiagnosticFailures = Array(recentDiagnosticFailures.suffix(10))
    }

    private func openPrintersAndScanners() {
        if let settings = URL(string: "x-apple.systempreferences:com.apple.Print-Scan-Settings.extension") {
            NSWorkspace.shared.open(settings)
        }
    }
}

private struct TestPrintSection: View {
    let configuration: InstallConfigurationSnapshot
    @State private var confirmsPrint = false
    @State private var isSubmitting = false
    @State private var submission: String?
    @State private var errorMessage: String?
    @State private var paperConfirmed = false

    var body: some View {
        GroupBox("测试打印") {
            VStack(alignment: .leading, spacing: 8) {
                Text(configuration.displayName)
                Button("打印一张测试页") { confirmsPrint = true }
                    .disabled(isSubmitting || (submission != nil && !paperConfirmed))
                if isSubmitting {
                    ProgressView("正在提交测试页…")
                }
                if let submission {
                    Text(submission).font(.callout)
                    if paperConfirmed {
                        Text("已确认收到测试页").foregroundStyle(.green)
                    } else {
                        Text("请在打印机出纸后确认。")
                        Button("已收到测试页") { paperConfirmed = true }
                    }
                }
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .alert("打印一张测试页？", isPresented: $confirmsPrint) {
            Button("打印") { submit() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将向「\(configuration.displayName)」发送一页黑白测试文档，使用一张纸和少量碳粉。")
        }
    }

    private func submit() {
        guard !isSubmitting else { return }
        let page = TestPrintPage(frame: NSRect(x: 0, y: 0, width: 612, height: 792))
        let pdf = page.dataWithPDF(inside: page.bounds)
        let queueName = configuration.queueName
        isSubmitting = true
        paperConfirmed = false
        submission = nil
        errorMessage = nil

        Task {
            defer { isSubmitting = false }
            do {
                submission = try await Task.detached(priority: .userInitiated) {
                    try Self.submitPDF(pdf, to: queueName)
                }.value
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private nonisolated static func submitPDF(_ pdf: Data, to queueName: String) throws -> String {
        let queue = try PrinterConfiguration.validatedQueueName(queueName)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("HP-Laser-102w-Test.pdf")
        try pdf.write(to: file)

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/lp")
        process.arguments = ["-d", queue, "-n", "1", "-t", "HP Laser 102w Test Page", file.path]
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw HP102WCTLExecutionError.commandFailed(command: "lp", exitCode: process.terminationStatus, message: "测试页提交失败。\(message)")
        }
        return message.isEmpty ? "测试页已提交。" : "测试页已提交。\(message)"
    }
}

private final class TestPrintPage: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        let heading: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 22), .foregroundColor: NSColor.black
        ]
        let body: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.black
        ]
        ("HP Laser 102w — Test Page" as NSString).draw(at: NSPoint(x: 72, y: 680), withAttributes: heading)
        ("ABCDEFGHIJKLMNOPQRSTUVWXYZ\nabcdefghijklmnopqrstuvwxyz\n0123456789" as NSString)
            .draw(at: NSPoint(x: 72, y: 604), withAttributes: body)
        NSColor.black.setFill()
        NSRect(x: 72, y: 580, width: 300, height: 1).fill()
    }
}

private struct InfoRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .foregroundStyle(.secondary)

            Spacer(minLength: 16)

            Text(value)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .font(.callout)
    }
}
