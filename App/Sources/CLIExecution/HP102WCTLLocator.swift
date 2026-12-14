import Foundation

struct HP102WCTLCLIStatus: Sendable, Equatable {
    let path: String
    let exists: Bool
    let isRegularFile: Bool
    let isExecutable: Bool
    let ownerUID: Int?
    let ownerGID: Int?
    let isRootOwned: Bool

    var isReady: Bool {
        exists && isRegularFile && isExecutable && isRootOwned
    }

    var summary: String {
        if !exists { return "未安装固定 CLI" }
        if !isRegularFile { return "固定 CLI 路径不是普通文件" }
        if !isExecutable { return "固定 CLI 不可执行" }
        if !isRootOwned { return "固定 CLI 属主不是 root:wheel" }
        return "固定 CLI 就绪"
    }
}

protocol HP102WCTLLocating: Sendable {
    func locate() -> HP102WCTLCLIStatus
}

struct HP102WCTLDefaultLocator: HP102WCTLLocating, Sendable {
    let cliPath: String

    init(cliPath: String = AppResourceLocator.pkgCLIPath) {
        self.cliPath = cliPath
    }

    func locate() -> HP102WCTLCLIStatus {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        let exists = fileManager.fileExists(atPath: cliPath, isDirectory: &isDirectory)
        let isRegularFile = exists && !isDirectory.boolValue
        let isExecutable = isRegularFile && fileManager.isExecutableFile(atPath: cliPath)
        let attributes = (try? fileManager.attributesOfItem(atPath: cliPath)) ?? [:]
        let ownerUID = (attributes[.ownerAccountID] as? NSNumber)?.intValue
        let ownerGID = (attributes[.groupOwnerAccountID] as? NSNumber)?.intValue
        let isRootOwned = ownerUID == 0 && ownerGID == 0

        return HP102WCTLCLIStatus(
            path: cliPath,
            exists: exists,
            isRegularFile: isRegularFile,
            isExecutable: isExecutable,
            ownerUID: ownerUID,
            ownerGID: ownerGID,
            isRootOwned: isRootOwned
        )
    }

}
