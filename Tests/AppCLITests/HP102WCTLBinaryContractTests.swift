import Foundation
import XCTest

final class HP102WCTLBinaryContractTests: XCTestCase {
    private struct CLIOutput: Decodable {
        let command: String
        let ok: Bool
        let status: String
        let message: String
        let data: [String: JSONValue]?
    }

    private enum JSONValue: Decodable {
        case string(String)
        case bool(Bool)
        case object([String: JSONValue])
        case array([JSONValue])
        case number(Double)
        case null

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .null
            } else if let value = try? container.decode(Bool.self) {
                self = .bool(value)
            } else if let value = try? container.decode(String.self) {
                self = .string(value)
            } else if let value = try? container.decode([String: JSONValue].self) {
                self = .object(value)
            } else if let value = try? container.decode([JSONValue].self) {
                self = .array(value)
            } else {
                self = .number(try container.decode(Double.self))
            }
        }

        var stringValue: String? {
            if case .string(let value) = self { return value }
            return nil
        }

        var boolValue: Bool? {
            if case .bool(let value) = self { return value }
            return nil
        }
    }

    private var cliURL: URL {
        Bundle(for: Self.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("hp102wctl", isDirectory: false)
    }

    private func runCLI(_ arguments: [String]) throws -> (exitCode: Int32, output: CLIOutput) {
        let executable = cliURL
        XCTAssertTrue(
            FileManager.default.isExecutableFile(atPath: executable.path),
            "未找到测试依赖构建产物：\(executable.path)"
        )

        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()

        let stdoutText = String(
            decoding: stdout.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        )
        let stderrText = String(
            decoding: stderr.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        )
        XCTAssertFalse(stdoutText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       "CLI 未输出 JSON；stderr: \(stderrText)")
        let output = try JSONDecoder().decode(CLIOutput.self, from: Data(stdoutText.utf8))
        return (process.terminationStatus, output)
    }

    func testVersionReturnsVersionJSONAndZeroExit() throws {
        let (exitCode, output) = try runCLI(["version"])

        XCTAssertEqual(exitCode, 0)
        XCTAssertEqual(output.command, "version")
        XCTAssertTrue(output.ok)
        XCTAssertEqual(output.status, "ok")
        XCTAssertNotNil(output.data?["cliVersion"]?.stringValue)
        XCTAssertEqual(output.data?["requiresRoot"]?.boolValue, false)
    }

    func testUnknownCommandReturnsStructuredErrorAndExitTwo() throws {
        let (exitCode, output) = try runCLI(["not-a-real-command"])

        XCTAssertEqual(exitCode, 2)
        XCTAssertEqual(output.command, "not-a-real-command")
        XCTAssertFalse(output.ok)
        XCTAssertEqual(output.status, "unknown_command")
        XCTAssertTrue((output.data?["availableCommands"]?.stringValue ?? "").contains("version"))
    }

    func testMissingSubcommandReturnsStructuredErrorWithoutWriting() throws {
        let (exitCode, output) = try runCLI([])

        XCTAssertEqual(exitCode, 1)
        XCTAssertEqual(output.command, "")
        XCTAssertFalse(output.ok)
        XCTAssertEqual(output.status, "error")
        XCTAssertTrue(output.message.contains("缺少子命令"))
    }

    func testVersionRejectsUnexpectedArguments() throws {
        let (exitCode, output) = try runCLI(["version", "--resource-root", "/tmp"])

        XCTAssertEqual(exitCode, 1)
        XCTAssertFalse(output.ok)
        XCTAssertEqual(output.status, "error")
        XCTAssertTrue(output.message.contains("不接受参数"))
    }

    func testPreflightRejectsResourceRootOutsideManagedInstallTree() throws {
        // The CLI runs as root for writes; a caller-provided resource root must
        // not let it load filter/PPD assets from an arbitrary directory.
        let (exitCode, output) = try runCLI([
            "preflight",
            "--configuration-json-base64",
            "e30=",
            "--resource-root",
            "/tmp"
        ])

        XCTAssertEqual(exitCode, 1)
        XCTAssertFalse(output.ok)
        XCTAssertEqual(output.status, "error")
        XCTAssertTrue(output.message.contains("受管安装目录"))
    }

    func testPreflightRejectsMissingResourceRootBeforeDetection() throws {
        let missing = "/Library/Printers/HP-Laser-102w-does-not-exist"
        let (exitCode, output) = try runCLI([
            "preflight",
            "--configuration-json-base64",
            "e30=",
            "--resource-root",
            missing
        ])

        XCTAssertEqual(exitCode, 1)
        XCTAssertFalse(output.ok)
        XCTAssertEqual(output.status, "error")
        XCTAssertTrue(output.message.contains("必须是已存在的目录"))
    }

    func testPreflightRejectsMalformedConfigurationBeforeDetection() throws {
        let (exitCode, output) = try runCLI([
            "preflight",
            "--configuration-json-base64",
            "not-base64-json"
        ])

        XCTAssertEqual(exitCode, 1)
        XCTAssertFalse(output.ok)
        XCTAssertEqual(output.status, "error")
        XCTAssertTrue(output.message.contains("Base64"))
    }

    func testWriteCommandWithoutRootIsRejectedBeforeWriting() throws {
        guard geteuid() != 0 else {
            throw XCTSkip("测试进程以 root 运行；跳过非 root 写命令拒绝用例。")
        }

        let (exitCode, output) = try runCLI(["uninstall"])

        XCTAssertEqual(exitCode, 1)
        XCTAssertFalse(output.ok)
        XCTAssertEqual(output.status, "requires_root")
        XCTAssertTrue(output.message.contains("需要 root 权限"))
    }
}
