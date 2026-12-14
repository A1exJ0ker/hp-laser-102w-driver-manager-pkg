import Foundation
import Combine
import Darwin
import Network

// NetService is transferred from its delegate callback to the main actor.
// The wrapped instance is accessed only after entering the main actor.
private struct DiscoveryTransfer<Value>: @unchecked Sendable {
    let value: Value
}

struct DiscoveredPrinter: Identifiable {
    let id: String
    let name: String
    let serviceType: String
    let domain: String
    var hostName: String?
    var port: Int?
    var isResolved: Bool
    var resourcePath: String? = nil

    var connectionState: PrinterConnectionState = .notChecked
    var ippMakeAndModel: String?
    var ippPrinterName: String?
    var ippPrinterUUID: UUID?
    var ippState: String?
    var ippVersions: [String] = []
    var documentFormats: [String] = []
    var isCheckingIPP = false
    fileprivate var ippCheckID: UUID?

    var endpoint: ManualPrinterEndpoint? {
        guard let hostName, let port, let resourcePath else { return nil }
        return try? ManualPrinterEndpoint.fromFields(
            hostName: hostName, portText: String(port),
            resourcePath: resourcePath, isSecure: serviceType.contains("_ipps.")
        )
    }

    var ippStatus: String {
        connectionState.displayMessage
    }

    var connectionGuidance: String? {
        connectionState.guidance
    }

    var ippIdentityConfirmed: Bool? {
        connectionState.identityConfirmation
    }

    var modelHint: String {
        if ippIdentityConfirmed == true {
            return "已确认 HP Laser 102w"
        }
        if ippIdentityConfirmed == false {
            return "IPP 返回型号不匹配"
        }
        let value = "\(name) \(hostName ?? "")".lowercased()
        if value.contains("102w") || value.contains("laser 102") {
            return "疑似 HP Laser 102w，待确认"
        }
        if value.contains("hp") {
            return "疑似 HP 打印机，型号待确认"
        }
        return "型号待确认"
    }
}

@MainActor
final class PrinterDiscoveryManager: NSObject, ObservableObject {
    @Published private(set) var printers: [DiscoveredPrinter] = []
    @Published private(set) var isScanning = false
    @Published private(set) var automaticallyRefreshDiscovery = false
    @Published private(set) var status = "尚未扫描"
    @Published private(set) var errorMessage: String?

    private var browsers: [NetServiceBrowser] = []
    private var services: [String: NetService] = [:]
    private var records: [String: DiscoveredPrinter] = [:]
    private var scanTimeoutTask: Task<Void, Never>?
    private var networkMonitor: NWPathMonitor?
    private var networkRescan: Task<Void, Never>?
    private var hasObservedNetwork = false
    private var discoveryRefreshTask: Task<Void, Never>?
    private var networkIsReachable = false
    private let scanTimeoutNanoseconds: UInt64 = 10_000_000_000

    func monitorNetworkChanges() {
        guard networkMonitor == nil else { return }
        let monitor = NWPathMonitor()
        networkMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let reachable = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.networkIsReachable = reachable
                defer { self.hasObservedNetwork = true }
                guard self.hasObservedNetwork else { return }
                self.networkRescan?.cancel()
                guard reachable else { return }
                self.networkRescan = Task { [weak self] in
                    do {
                        try await Task.sleep(for: .seconds(2))
                    } catch {
                        return
                    }
                    guard let self, self.automaticallyRefreshDiscovery, !self.isScanning else { return }
                    self.scanBonjour()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "PrinterDiscovery.Network"))
    }

    func startScan() {
        automaticallyRefreshDiscovery = true
        if discoveryRefreshTask == nil {
            discoveryRefreshTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(60))
                    } catch {
                        return
                    }
                    guard let self else { return }
                    if self.networkIsReachable, !self.isScanning {
                        self.scanBonjour()
                    }
                }
            }
        }
        scanBonjour()
    }

    private func scanBonjour() {
        finishScan(timedOut: false)

        records.removeAll()
        services.values.forEach { $0.stop() }
        services.removeAll()
        refreshPrinterList()

        errorMessage = nil
        status = "正在搜索局域网打印机……"
        isScanning = true

        for type in ["_ipp._tcp.", "_ipps._tcp."] {
            let browser = NetServiceBrowser()
            browser.delegate = self
            browsers.append(browser)
            browser.searchForServices(ofType: type, inDomain: "local.")
        }

        scanTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: self?.scanTimeoutNanoseconds ?? 10_000_000_000)
            } catch {
                return
            }

            guard let self, self.isScanning else { return }
            self.finishScan(timedOut: true)
        }
    }

    func stopScan() {
        automaticallyRefreshDiscovery = false
        discoveryRefreshTask?.cancel()
        discoveryRefreshTask = nil
        networkRescan?.cancel()
        networkRescan = nil
        finishScan(timedOut: false)
    }

    private func finishScan(timedOut: Bool) {
        scanTimeoutTask?.cancel()
        scanTimeoutTask = nil

        browsers.forEach { $0.stop() }
        browsers.removeAll()
        isScanning = false

        if timedOut {
            status = printers.isEmpty
                ? "扫描超时，未发现打印服务"
                : "扫描超时，已发现 \(printers.count) 个打印服务"
        } else if !printers.isEmpty {
            status = "已发现 \(printers.count) 个打印服务"
        } else if status == "正在搜索局域网打印机……" {
            status = "扫描已停止，尚未发现打印服务"
        }
    }

    func checkIPP(for printer: DiscoveredPrinter) {
        guard var record = records[printer.id] else { return }
        guard record.isResolved,
              let hostName = record.hostName,
              let port = record.port else {
            return
        }

        guard let resourcePath = record.resourcePath,
              !resourcePath.isEmpty else {
            record.connectionState = .ippUnavailableOrPathInvalid(
                "Bonjour 未提供 IPP 资源路径（TXT rp）"
            )
            records[record.id] = record
            refreshPrinterList()
            return
        }

        guard !record.isCheckingIPP else { return }

        record.isCheckingIPP = true
        record.connectionState = .checking
        record.ippMakeAndModel = nil
        record.ippPrinterName = nil
        record.ippPrinterUUID = nil
        record.ippCheckID = UUID()
        record.ippState = nil
        record.ippVersions = []
        record.documentFormats = []
        records[record.id] = record
        refreshPrinterList()

        let snapshot = record

        Task { [weak self] in
            guard let self else { return }

            do {
                let result = try await IPPPrinterClient.query(
                    hostName: hostName,
                    port: port,
                    resourcePath: resourcePath,
                    isSecure: snapshot.serviceType.contains("_ipps.")
                )

                guard var latest = self.records[snapshot.id],
                      latest.ippCheckID == snapshot.ippCheckID else { return }

                latest.isCheckingIPP = false
                let model = result.makeAndModel?.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )

                latest.ippMakeAndModel = model?.isEmpty == false ? model : nil
                latest.ippPrinterName = result.printerName
                latest.ippPrinterUUID = result.printerUUID
                latest.ippState = result.printerState
                latest.ippVersions = result.ippVersions
                latest.documentFormats = result.documentFormats

                if let model, !model.isEmpty {
                    latest.connectionState = IPPProtocolCodec.isTargetModel(model)
                        ? .confirmed(model)
                        : .modelMismatch(model)
                } else {
                    latest.connectionState = .modelMissing
                }

                self.records[snapshot.id] = latest
                self.refreshPrinterList()

            } catch {
                guard var latest = self.records[snapshot.id],
                      latest.ippCheckID == snapshot.ippCheckID else { return }
                latest.isCheckingIPP = false
                latest.ippMakeAndModel = nil
                latest.ippPrinterName = nil
                latest.ippState = nil
                latest.ippVersions = []
                latest.documentFormats = []
                latest.connectionState = IPPProtocolCodec.connectionState(
                    for: error,
                    port: port
                )
                self.records[snapshot.id] = latest
                self.refreshPrinterList()
            }
        }
    }

    private func refreshPrinterList() {
        printers = records.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private func publish(_ record: DiscoveredPrinter) {
        records[record.id] = record
        refreshPrinterList()
        status = "设备列表共 \(printers.count) 台"
    }

    private func key(for service: NetService) -> String {
        "\(service.type)|\(service.domain)|\(service.name)"
    }
}

extension PrinterDiscoveryManager: NetServiceBrowserDelegate {
    nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        let transfer = DiscoveryTransfer(value: service)
        let browserTransfer = DiscoveryTransfer(value: browser)
        Task { @MainActor [weak self] in
            guard let self, self.browsers.contains(where: { $0 === browserTransfer.value }) else { return }
            let service = transfer.value
            let id = self.key(for: service)
            guard self.services[id] == nil else { return }

            self.services[id] = service
            service.delegate = self
            self.publish(
                DiscoveredPrinter(
                    id: id,
                    name: service.name,
                    serviceType: service.type,
                    domain: service.domain,
                    hostName: nil,
                    port: nil,
                    isResolved: false
                )
            )
            service.resolve(withTimeout: 6)
        }
    }

    nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didNotSearch errorDict: [String: NSNumber]
    ) {
        let transfer = DiscoveryTransfer(value: browser)
        Task { @MainActor [weak self] in
            guard let self, self.browsers.contains(where: { $0 === transfer.value }) else { return }
            self.errorMessage = "Bonjour 搜索失败：\(errorDict)"
            self.finishScan(timedOut: false)
            self.status = "搜索失败"
        }
    }
}

extension PrinterDiscoveryManager: NetServiceDelegate {
    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let transfer = DiscoveryTransfer(value: sender)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let sender = transfer.value
            let id = self.key(for: sender)
            guard self.services[id] === sender, var record = self.records[id] else { return }
            record.hostName = sender.hostName
            record.port = sender.port
            record.isResolved = true

            if let txtData = sender.txtRecordData() {
                let entries = NetService.dictionary(fromTXTRecord: txtData)
                if let pathData = entries["rp"],
                   let path = String(data: pathData, encoding: .utf8),
                   !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    record.resourcePath = path
                }
            }

            self.publish(record)
            self.checkIPP(for: record)
        }
    }

    nonisolated func netService(
        _ sender: NetService,
        didNotResolve errorDict: [String: NSNumber]
    ) {
        // 服务仍保留在列表中；解析失败不等于设备不存在。
    }
}
