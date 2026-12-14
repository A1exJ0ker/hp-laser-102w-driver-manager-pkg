import Foundation
import Darwin

/// 检测阶段所有系统交互的依赖注入点。测试通过 mock 覆盖每一项，
/// 产品代码不直接触发写操作。所有闭包都标记为 @Sendable，以便本结构体在
/// Swift 6 并发模式下满足 Sendable 约束。
struct DetectionDependencies: Sendable {
    var commandRunner: @Sendable (String, [String]) throws -> CUPSCommandResult = {
        launchPath, arguments in
        try CUPSQueueConfigurator.processRunner()(launchPath, arguments)
    }
    var hashProvider: @Sendable (URL) -> String? = { url in
        DriverResourceIntegrity.sha256(of: url)
    }
    var resourceRootProvider: @Sendable () -> URL? = {
        AppResourceLocator.locateDriverRoot(preferPKG: true)
    }
    var fileTypeProvider: @Sendable (URL) -> String? = { url in
        DetectionSnapshotService.defaultFileTypeProvider(at: url)
    }
    var now: @Sendable () -> Date = Date.init
}

/// 固定 CLI 内唯一的检测引擎。
///
/// 一次 `detect` 只执行最小只读命令集：
/// `lpstat -r`、`lpstat -e`、目标队列的 `-p <name> -l` / `-v <name>` / `-a <name>`。
/// 每个唯一路径的 SHA256 与文件类型都只计算一次，并返回同一份不可变快照。
/// 所有 lpstat 调用都先经过 `DetectionCommandPolicy` 白名单守卫。
enum DetectionSnapshotService {

    private static let expectedPPDConfigurationChecks: [(String, String)] = [
        ("cupsFilter", DriverDiagnostics.expectedCUPSFilterLine),
        ("resolution", "*DefaultResolution: 300dpi"),
        ("colorDevice", "*ColorDevice: False"),
        ("colorSpace", "*DefaultColorSpace: Gray")
    ]

    // MARK: - Entry point

    static func detect(
        configuration: InstallConfigurationSnapshot?,
        dependencies: DetectionDependencies = DetectionDependencies(),
        gateReportProvider: () -> InstallExecutionGateReport
    ) -> DetectionSnapshot {
        let now = dependencies.now()
        let gateReport = gateReportProvider()
        let queueName = configuration?.queueName

        let scheduler = run(
            ["-r"],
            dependencies: dependencies,
            missingQueueName: nil
        )
        let enumeration = run(
            ["-e"],
            dependencies: dependencies,
            missingQueueName: nil
        )
        let queueNames = parseQueueNames(enumeration.output)

        var hashCache: [String: String?] = [:]
        var fileTypeCache: [String: String?] = [:]

        let driverRoot = dependencies.resourceRootProvider()
        let manifestState: DetectionTriState
        var manifestErrors: [String] = []
        var driverID = DriverResourceIntegrity.expectedDriverID
        var driverName = "HP Laser 102w"
        var bundledDriverVersion: String?

        if let driverRoot,
           DriverResourceIntegrity.isRegularFileWithoutSymlink(
               driverRoot.appendingPathComponent("manifest.json")
           ),
           let data = try? Data(
               contentsOf: driverRoot.appendingPathComponent("manifest.json")
           ),
           let manifest = try? DriverResourceIntegrity.decodeManifest(from: data) {
            manifestErrors = DriverResourceIntegrity.manifestValidationErrors(manifest)
            manifestState = manifestErrors.isEmpty ? .success : .failure
            driverID = manifest.driver.id
            driverName = manifest.driver.name
            if manifestErrors.isEmpty, let upstream = manifest.thirdParty {
                bundledDriverVersion = "\(upstream.name) \(upstream.version)"
            }
        } else {
            manifestErrors = ["无法读取或解码 manifest.json"]
            manifestState = .unknown
        }

        let embeddedFilterPath = driverRoot?
            .appendingPathComponent(DriverResourceIntegrity.expectedFilterPath)
            .standardizedFileURL.path ?? ""
        let embeddedPPDPath = driverRoot?
            .appendingPathComponent(DriverResourceIntegrity.expectedPPDPath)
            .standardizedFileURL.path ?? ""

        let embeddedFilter = inspectResource(
            embeddedFilterPath,
            expectedSHA256: DriverResourceIntegrity.expectedFilterSHA256,
            needsFileType: true,
            dependencies: dependencies,
            hashCache: &hashCache,
            fileTypeCache: &fileTypeCache
        )
        let embeddedPPD = inspectResource(
            embeddedPPDPath,
            expectedSHA256: DriverResourceIntegrity.expectedPPDSHA256,
            needsFileType: false,
            dependencies: dependencies,
            hashCache: &hashCache,
            fileTypeCache: &fileTypeCache
        )
        let systemFilter = inspectResource(
            DriverResourceIntegrity.expectedFilterInstallPath,
            expectedSHA256: DriverResourceIntegrity.expectedFilterSHA256,
            needsFileType: true,
            dependencies: dependencies,
            hashCache: &hashCache,
            fileTypeCache: &fileTypeCache
        )
        let systemPPDPath = queueName.map {
            CUPSQueueConfigurator.installedPPDURL(queueName: $0).path
        } ?? ""
        let systemPPD = inspectResource(
            systemPPDPath,
            expectedSHA256: DriverResourceIntegrity.expectedPPDSHA256,
            needsFileType: false,
            dependencies: dependencies,
            hashCache: &hashCache,
            fileTypeCache: &fileTypeCache
        )

        let embeddedPPDConfiguration = parsePPDConfiguration(
            at: embeddedPPDPath,
            resource: embeddedPPD
        )
        let systemPPDConfiguration = parsePPDConfiguration(
            at: systemPPDPath,
            resource: systemPPD
        )

        let parentURL = URL(
            fileURLWithPath: DriverResourceIntegrity.expectedFilterInstallPath
        ).deletingLastPathComponent()
        let directoryCheck = DriverInstallPreflight.inspectTargetDirectory(parentURL)
        let directoryState: DetectionTriState = directoryCheck.status == .passed
            ? .success
            : (directoryCheck.status == .unableToCheck ? .unknown : .failure)

        let systemFilterIdentity = deriveIdentity(
            for: systemFilter,
            at: DriverResourceIntegrity.expectedFilterInstallPath
        )

        var targetQueue: QueueDetection? = nil
        var queueDetail = ""
        var queueAcceptingDetail = ""

        if let queueName {
            let statusResult = run(
                ["-p", queueName, "-l"],
                dependencies: dependencies,
                missingQueueName: queueName
            )
            let deviceResult = run(
                ["-v", queueName],
                dependencies: dependencies,
                missingQueueName: nil
            )
            let acceptingResult = run(
                ["-a", queueName],
                dependencies: dependencies,
                missingQueueName: nil
            )

            queueDetail = statusResult.output
            queueAcceptingDetail = acceptingResult.output

            let existsState: DetectionTriState
            switch statusResult.state {
            case .success:
                existsState = statusResult.output.isEmpty ? .unknown : .success
            case .failure:
                // 只有明确“队列名称无效”才能判定不存在；其他错误一律 unknown。
                let combined = statusResult.output + "\n" + statusResult.error
                existsState = DriverInstallPreflight.isMissingQueueResponse(
                    combined,
                    queueName: queueName
                ) ? .failure : .unknown
            case .unknown:
                existsState = .unknown
            }

            let enabledState = statusResult.state == .success
                ? parseEnabledState(statusResult.output) : .unknown
            let acceptingState = acceptingResult.state == .success
                ? parseAcceptingState(acceptingResult.output) : .unknown
            let deviceURI = deviceResult.state == .success
                ? PrinterDeviceURI.parse(fromLPStat: deviceResult.output)
                : nil
            let ppdPath = "/etc/cups/ppd/\(queueName).ppd"
            let ppdDetails = parsePPDDetails(at: ppdPath, resource: systemPPD)

            targetQueue = QueueDetection(
                queueName: queueName,
                ownershipRaw: ManagedQueueRecord.ownership(queueName, uri: deviceURI),
                exists: existsState,
                enabled: enabledState,
                accepting: acceptingState,
                deviceURI: deviceURI,
                ppdPath: ppdPath,
                ppdExists: systemPPD.exists,
                ppdDetails: ppdDetails,
                missingFilterPaths: missingFilterPaths(for: ppdDetails),
                duplicateQueueNames: [],
                detail: statusResult.output
            )
        }

        let inspectedQueues: [QueueDetection] = queueNames.map { name in
            if let targetQueue, name == targetQueue.queueName {
                return targetQueue
            }

            let ppdPath = "/etc/cups/ppd/\(name).ppd"
            let ppdExists = pathExists(ppdPath)
            let ppdDetails = ppdExists ? parsePPDDetails(at: ppdPath, resource: nil) : nil
            let status = run(["-p", name, "-l"], dependencies: dependencies, missingQueueName: name)
            let accepting = run(["-a", name], dependencies: dependencies, missingQueueName: nil)
            let device = run(["-v", name], dependencies: dependencies, missingQueueName: nil)
            let deviceURI = device.state == .success ? PrinterDeviceURI.parse(fromLPStat: device.output) : nil

            return QueueDetection(
                queueName: name,
                ownershipRaw: ManagedQueueRecord.ownership(name, uri: deviceURI),
                exists: status.state == .success && status.output.isEmpty ? .unknown : status.state,
                enabled: status.state == .success ? parseEnabledState(status.output) : .unknown,
                accepting: accepting.state == .success ? parseAcceptingState(accepting.output) : .unknown,
                deviceURI: deviceURI,
                ppdPath: ppdPath,
                ppdExists: ppdExists,
                ppdDetails: ppdDetails,
                missingFilterPaths: missingFilterPaths(for: ppdDetails),
                duplicateQueueNames: [],
                detail: status.output
            )
        }

        let allQueues = inspectedQueues.map { queue in
            let duplicates = inspectedQueues.compactMap { peer -> String? in
                guard queue.queueName != peer.queueName,
                      let uri = queue.deviceURI, let otherURI = peer.deviceURI,
                      PrinterDeviceURI.matches(uri, otherURI) else { return nil }
                return peer.queueName
            }
            return QueueDetection(
                queueName: queue.queueName, ownershipRaw: queue.ownershipRaw,
                exists: queue.exists, enabled: queue.enabled, accepting: queue.accepting,
                deviceURI: queue.deviceURI, ppdPath: queue.ppdPath, ppdExists: queue.ppdExists,
                ppdDetails: queue.ppdDetails, missingFilterPaths: queue.missingFilterPaths,
                duplicateQueueNames: duplicates, detail: queue.detail
            )
        }

        let isRoot = geteuid() == 0
        let versionOK = isAtLeastMinimumMacOS(
            DriverResourceIntegrity.expectedMinimumMacOSVersion
        )
        let macOSVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let architecture = embeddedFilter.fileType?.contains("arm64") == true
            ? "arm64"
            : "unknown"

        let reasons = gatherReasons(
            configuration: configuration,
            versionOK: versionOK,
            driverRootResolved: driverRoot != nil,
            manifestState: manifestState,
            manifestErrors: manifestErrors,
            embeddedFilter: embeddedFilter,
            embeddedPPD: embeddedPPD,
            systemFilter: systemFilter,
            directoryState: directoryState,
            directoryDetail: directoryCheck.details,
            schedulerState: scheduler.state,
            enumerationState: enumeration.state,
            targetQueue: targetQueue
        )

        let connection = configuration?.connectionState
        let connectionConfirmed = connection?.identityConfirmation == true
        var blockers = reasons.blockingReasons
        if configuration != nil && !connectionConfirmed {
            blockers.append("尚未通过 IPP 确认目标打印机型号")
        }

        return DetectionSnapshot(
            generatedAt: now,
            configurationChangeToken: configuration?.changeToken ?? "",
            driverID: driverID,
            driverName: driverName,
            macOSVersion: macOSVersion,
            meetsMinimumMacOS: versionOK ? .success : .failure,
            architecture: architecture,
            helperIsRoot: isRoot ? .success : .failure,
            driverRootResolved: driverRoot != nil,
            manifestValid: manifestState,
            manifestErrors: manifestErrors,
            embeddedFilter: embeddedFilter,
            embeddedPPD: embeddedPPD,
            systemFilter: systemFilter,
            systemPPD: systemPPD,
            scheduler: scheduler.state,
            targetQueueName: queueName,
            targetQueue: targetQueue,
            allQueues: allQueues,
            recoveryStatus: gateReport.recoveryReport?.status ?? .manualIntervention,
            gateStatus: gateReport.status,
            canProducePlan: blockers.isEmpty,
            blockingReasons: blockers,
            unknownReasons: reasons.unknownReasons,
            schedulerDetail: scheduler.output,
            queueDetail: queueDetail,
            queueAcceptingDetail: queueAcceptingDetail,
            queueEnumeration: enumeration.state,
            embeddedPPDConfiguration: embeddedPPDConfiguration,
            systemPPDConfiguration: systemPPDConfiguration,
            targetDirectoryStatus: directoryState,
            targetDirectoryDetail: directoryCheck.details,
            systemFilterIdentity: systemFilterIdentity,
            printerConnection: connection,
            bundledDriverVersion: bundledDriverVersion
        )
    }

    // MARK: - Command boundary

    private struct CommandOutcome {
        let result: CUPSCommandResult?
        let state: DetectionTriState
        let output: String
        let error: String
    }

    private static func run(
        _ arguments: [String],
        dependencies: DetectionDependencies,
        missingQueueName: String?
    ) -> CommandOutcome {
        guard DetectionCommandPolicy.isReadOnlyLPStatArguments(arguments) else {
            return CommandOutcome(
                result: nil,
                state: .unknown,
                output: "",
                error: "检测参数未通过只读白名单"
            )
        }

        do {
            let result = try dependencies.commandRunner(
                CUPSQueueConfigurator.lpstatPath,
                arguments
            )
            let output = result.stdout.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            let error = result.stderr.trimmingCharacters(
                in: .whitespacesAndNewlines
            )

            if result.exitCode == 0 {
                return CommandOutcome(
                    result: result,
                    state: .success,
                    output: output,
                    error: error
                )
            }

            if let missingQueueName,
               DriverInstallPreflight.isMissingQueueResponse(
                   output + "\n" + error,
                   queueName: missingQueueName
               ) {
                return CommandOutcome(
                    result: result,
                    state: .failure,
                    output: output,
                    error: error
                )
            }

            return CommandOutcome(
                result: result,
                state: .unknown,
                output: output,
                error: error
            )
        } catch {
            return CommandOutcome(
                result: nil,
                state: .unknown,
                output: "",
                error: "命令启动失败"
            )
        }
    }

    // MARK: - Resource facts

    private static func inspectResource(
        _ path: String,
        expectedSHA256: String,
        needsFileType: Bool,
        dependencies: DetectionDependencies,
        hashCache: inout [String: String?],
        fileTypeCache: inout [String: String?]
    ) -> ResourceInspection {
        guard !path.isEmpty else {
            return ResourceInspection(
                path: path,
                exists: false,
                isRegularFileWithoutSymlink: false,
                sha256: nil,
                expectedSHA256: expectedSHA256,
                matches: .unknown,
                fileType: nil,
                hasExecutableBit: nil,
                permissions: nil,
                ownershipDescription: nil
            )
        }

        let url = URL(fileURLWithPath: path)
        let exists = pathExists(path)
        let isRegular = exists && DriverResourceIntegrity.isRegularFileWithoutSymlink(url)

        let hash: String?
        if let cached = hashCache[path] {
            hash = cached
        } else {
            let calculated = isRegular ? dependencies.hashProvider(url) : nil
            hashCache[path] = calculated
            hash = calculated
        }

        let fileType: String?
        if needsFileType, isRegular {
            if let cached = fileTypeCache[path] {
                fileType = cached
            } else {
                let calculated = dependencies.fileTypeProvider(url)
                fileTypeCache[path] = calculated
                fileType = calculated
            }
        } else {
            fileType = nil
        }

        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let permissions = (attributes?[.posixPermissions] as? NSNumber)?.intValue
        let owner = attributes?[.ownerAccountName] as? String
        let group = attributes?[.groupOwnerAccountName] as? String
        let executable = permissions.map { ($0 & 0o111) != 0 }
        let ownership = owner.map { ownerValue in
            "owner=\(ownerValue), group=\(group ?? "未知"), mode=\(permissions.map { String(format: "%04o", $0) } ?? "未知")"
        }

        let matches: DetectionTriState
        if !exists || !isRegular {
            matches = .failure
        } else if hash == nil {
            matches = .unknown
        } else {
            matches = hash == expectedSHA256 ? .success : .failure
        }

        return ResourceInspection(
            path: path,
            exists: exists,
            isRegularFileWithoutSymlink: isRegular,
            sha256: hash,
            expectedSHA256: expectedSHA256,
            matches: matches,
            fileType: fileType,
            hasExecutableBit: executable,
            permissions: permissions,
            ownershipDescription: ownership
        )
    }

    private static func pathExists(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }

        var info = stat()
        return path.withCString { Darwin.lstat($0, &info) } == 0
    }

    private static func deriveIdentity(
        for resource: ResourceInspection,
        at path: String
    ) -> InstallTargetFileIdentity? {
        guard resource.exists,
              resource.isRegularFileWithoutSymlink,
              let hash = resource.sha256,
              resource.matches != .unknown else {
            return nil
        }

        guard let metadata = try? DriverInstallAtomicInstaller.verifyExistingTarget(
            expectedSHA256: hash,
            requireRootOwnership: false
        ) else {
            return nil
        }

        return InstallTargetFileIdentity(
            targetPath: path,
            sha256: hash,
            size: metadata.size,
            device: metadata.device,
            inode: metadata.inode
        )
    }

    // MARK: - PPD facts

    private static func readTextFile(at path: String) -> String? {
        guard !path.isEmpty,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return nil
        }

        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }

        return String(data: data, encoding: .isoLatin1)
    }

    private static func ppdValue(_ line: String) -> String? {
        guard let colonIndex = line.firstIndex(of: ":") else { return nil }

        var value = line[line.index(after: colonIndex)...].trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
            value.removeFirst()
            value.removeLast()
        }

        return value.isEmpty ? nil : value
    }

    private static func parsePPDDetails(
        at path: String,
        resource: ResourceInspection?
    ) -> DetectionPPDDetails? {
        guard let contents = readTextFile(at: path) else { return nil }

        var manufacturer: String?
        var modelName: String?
        var nickName: String?
        var filterPaths: [String] = []

        for line in contents.split(whereSeparator: \.isNewline) {
            let value = String(line)

            if value.hasPrefix("*Manufacturer:") {
                manufacturer = ppdValue(value)
            } else if value.hasPrefix("*ModelName:") {
                modelName = ppdValue(value)
            } else if value.hasPrefix("*NickName:") {
                nickName = ppdValue(value)
            } else if (value.hasPrefix("*cupsFilter:") || value.hasPrefix("*cupsFilter2:")),
                      let filterLine = ppdValue(value),
                      let filterPath = filterLine
                          .split(whereSeparator: \.isWhitespace)
                          .last {
                if filterPath.hasPrefix("/") {
                    filterPaths.append(String(filterPath))
                } else if filterPath == "rastertoqpdl" {
                    filterPaths.append(DriverResourceIntegrity.expectedFilterInstallPath)
                }
            }
        }

        _ = resource
        return DetectionPPDDetails(
            manufacturer: manufacturer,
            modelName: modelName,
            nickName: nickName,
            filterPaths: Array(Set(filterPaths)).sorted()
        )
    }

    private static func parsePPDConfiguration(
        at path: String,
        resource: ResourceInspection
    ) -> [String: Bool] {
        guard resource.exists else {
            return [:]
        }

        guard let contents = readTextFile(at: path) else {
            return [:]
        }

        var result: [String: Bool] = [:]
        for (key, expectedLine) in expectedPPDConfigurationChecks {
            result[key] = contents
                .components(separatedBy: .newlines)
                .contains { $0.trimmingCharacters(in: .whitespaces) == expectedLine }
        }
        return result
    }

    private static func missingFilterPaths(
        for details: DetectionPPDDetails?
    ) -> [String] {
        guard let details else { return [] }
        return details.filterPaths.filter { !pathExists($0) }
    }

    // MARK: - Queue facts

    private static func parseQueueNames(_ output: String) -> [String] {
        Array(Set(
            output.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { DetectionCommandPolicy.isReadOnlyLPStatArguments(["-p", $0]) }
        )).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
    }

    static func parseEnabledState(_ output: String) -> DetectionTriState {
        let lower = output.lowercased()

        if lower.contains("disabled") ||
            output.contains("已停用") ||
            output.contains("已禁用") {
            return .failure
        }

        if lower.contains("enabled since") ||
            output.contains("启用时间") ||
            output.contains("已启用") {
            return .success
        }

        return .unknown
    }

    static func parseAcceptingState(_ output: String) -> DetectionTriState {
        let lower = output.lowercased()

        if lower.contains("not accepting requests") ||
            output.contains("不接受请求") ||
            output.contains("未接受请求") {
            return .failure
        }

        if lower.contains("accepting requests since") ||
            output.contains("正在接受请求") {
            return .success
        }

        return .unknown
    }

    // MARK: - Reasons and plan eligibility

    private static func gatherReasons(
        configuration: InstallConfigurationSnapshot?,
        versionOK: Bool,
        driverRootResolved: Bool,
        manifestState: DetectionTriState,
        manifestErrors: [String],
        embeddedFilter: ResourceInspection,
        embeddedPPD: ResourceInspection,
        systemFilter: ResourceInspection,
        directoryState: DetectionTriState,
        directoryDetail: String,
        schedulerState: DetectionTriState,
        enumerationState: DetectionTriState,
        targetQueue: QueueDetection?
    ) -> (blockingReasons: [String], unknownReasons: [String]) {
        var blocking: [String] = []
        var unknown: [String] = []

        func require(_ condition: Bool, _ reason: String) {
            if !condition { blocking.append(reason) }
        }

        require(configuration != nil, "缺少有效的打印机配置")
        require(versionOK, "当前系统低于驱动要求的最低版本")
        require(driverRootResolved, "无法定位驱动资源目录")

        if manifestState == .unknown {
            unknown.append("无法读取或解码 manifest.json")
        }
        require(manifestState == .success, "驱动清单未通过可信校验")

        if embeddedFilter.matches == .unknown {
            unknown.append("无法计算内嵌过滤器 SHA256")
        }
        require(
            embeddedFilter.matches == .success,
            "内嵌过滤器缺失、类型异常或 SHA256 不匹配"
        )

        let architectureOK = embeddedFilter.fileType?.contains("arm64") == true &&
            embeddedFilter.fileType?.contains("Mach-O") == true
        if embeddedFilter.fileType == nil {
            unknown.append("无法读取内嵌过滤器文件类型")
        }
        require(architectureOK, "无法确认内嵌过滤器为 Mach-O arm64")

        if embeddedPPD.matches == .unknown {
            unknown.append("无法计算内嵌 PPD SHA256")
        }
        require(embeddedPPD.matches == .success, "内嵌 PPD 缺失或 SHA256 不匹配")

        if directoryState == .unknown {
            unknown.append("无法检查安装目录属性：" + directoryDetail)
        }
        require(directoryState == .success, "过滤器安装目录不满足安全要求")

        if systemFilter.matches == .unknown {
            unknown.append("无法计算现有系统过滤器 SHA256")
        }
        if systemFilter.exists && !systemFilter.isRegularFileWithoutSymlink {
            blocking.append("现有系统过滤器路径不安全")
        }
        if systemFilter.exists &&
            systemFilter.isRegularFileWithoutSymlink &&
            systemFilter.matches == .unknown {
            blocking.append("无法安全判断现有系统过滤器版本")
        }

        if schedulerState == .unknown {
            unknown.append("无法确认 CUPS 调度服务状态")
        }
        require(schedulerState == .success, "CUPS 调度服务无法响应")

        if enumerationState == .unknown {
            unknown.append("无法枚举 CUPS 队列")
        }

        if let targetQueue {
            switch targetQueue.exists {
            case .unknown:
                unknown.append("无法可靠判断目标队列是否存在")
                blocking.append("目标队列存在性状态未知")
            case .failure:
                break
            case .success:
                if targetQueue.enabled == .unknown {
                    unknown.append("目标队列启用状态无法识别")
                }
                if targetQueue.accepting == .unknown {
                    unknown.append("目标队列接受任务状态无法识别")
                }
            }

            if targetQueue.exists == .success && targetQueue.deviceURI == nil {
                unknown.append("目标队列存在但无法读取设备 URI")
                blocking.append("目标队列设备 URI 状态未知")
            }
        } else if configuration != nil {
            unknown.append("未检测目标队列")
            blocking.append("目标队列未检测")
        }

        return (blocking, unknown)
    }

    private static func isAtLeastMinimumMacOS(_ minimum: String) -> Bool {
        let components = minimum.split(
            separator: ".",
            omittingEmptySubsequences: false
        )

        guard components.count == 2 || components.count == 3 else {
            return false
        }

        let numbers = components.compactMap { Int($0) }
        guard numbers.count == components.count,
              numbers.allSatisfy({ $0 >= 0 }) else {
            return false
        }

        let current = ProcessInfo.processInfo.operatingSystemVersion
        let requiredMajor = numbers[0]
        let requiredMinor = numbers[1]
        let requiredPatch = numbers.count == 3 ? numbers[2] : 0

        if current.majorVersion != requiredMajor {
            return current.majorVersion > requiredMajor
        }
        if current.minorVersion != requiredMinor {
            return current.minorVersion > requiredMinor
        }
        return current.patchVersion >= requiredPatch
    }

    // MARK: - Default file type provider

    static func defaultFileTypeProvider(at url: URL) -> String? {
        let process = Process()
        let pipe = Pipe()

        process.executableURL = URL(fileURLWithPath: "/usr/bin/file")
        process.arguments = ["-b", url.path]
        process.standardOutput = pipe
        process.standardError = Pipe()

        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            guard process.terminationStatus == 0 else { return nil }

            return String(decoding: data, as: UTF8.self).trimmingCharacters(
                in: .whitespacesAndNewlines
            )
        } catch {
            return nil
        }
    }
}
