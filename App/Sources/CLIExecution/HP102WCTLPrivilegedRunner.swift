import Foundation
import AppKit

protocol HP102WCTLPrivilegedRunning: Sendable {
    func run(cliPath: String, arguments: [String]) async throws -> HP102WCTLCommandResult
}

/// Runs the fixed CLI through macOS administrator authorization.
/// No Terminal is opened. The command is a fixed argv array quoted into a shell
/// script; no user-controlled shell fragment is accepted.
///
/// Because `do shell script` throws on non-zero exit status, we wrap the CLI
/// invocation so the shell always exits 0 and returns a small envelope containing
/// the real exit code, stdout, and stderr. This preserves the CLI's JSON error
/// responses without requiring the CLI protocol to change.
struct HP102WCTLAppleScriptPrivilegedRunner: HP102WCTLPrivilegedRunning, Sendable {
    func run(cliPath: String, arguments: [String]) async throws -> HP102WCTLCommandResult {
        let shellCommand = Self.shellCommand(cliPath: cliPath, arguments: arguments)
        let appleScriptSource = "do shell script \"\(Self.appleScriptEscape(shellCommand))\" with administrator privileges"

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    guard let script = NSAppleScript(source: appleScriptSource) else {
                        throw HP102WCTLExecutionError.authorizationFailed("无法创建 AppleScript")
                    }
                    var errorInfo: NSDictionary?
                    let descriptor = script.executeAndReturnError(&errorInfo)
                    if let errorInfo {
                        let errorCode = (errorInfo[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? -1
                        let message = (errorInfo[NSAppleScript.errorMessage] as? String) ?? "AppleScript 执行失败"
                        if Self.isUserCancellation(code: errorCode, message: message) {
                            continuation.resume(throwing: HP102WCTLExecutionError.authorizationCancelled)
                        } else {
                            continuation.resume(throwing: HP102WCTLExecutionError.authorizationFailed(message))
                        }
                        return
                    }
                    let envelope = descriptor.stringValue ?? ""
                    let result = try Self.parseEnvelope(envelope)
                    continuation.resume(returning: result)
                } catch let error as HP102WCTLExecutionError {
                    continuation.resume(throwing: error)
                } catch {
                    continuation.resume(throwing: HP102WCTLExecutionError.authorizationFailed(error.localizedDescription))
                }
            }
        }
    }

    /// Test-only access to the generated shell script. Production code calls
    /// `shellCommand` from `run`; this wrapper exists so tests can assert on
    /// the `umask`/`trap` hardening without executing an admin prompt.
    static func testableShellCommand(cliPath: String, arguments: [String]) -> String {
        shellCommand(cliPath: cliPath, arguments: arguments)
    }

    private static func shellCommand(cliPath: String, arguments: [String]) -> String {
        let quotedArgv = ([cliPath] + arguments).map(shellQuote).joined(separator: " ")
        // Run as root through administrator privileges. Capture stdout/stderr and
        // real exit code in an envelope so non-zero CLI exits do not make
        // do-shell-script discard the JSON payload.
        return """
        umask 077; \
        OUT=$(mktemp /tmp/hp102wctl.out.XXXXXX); \
        ERR=$(mktemp /tmp/hp102wctl.err.XXXXXX); \
        trap 'rm -f "$OUT" "$ERR"' EXIT; \
        \(quotedArgv) >"$OUT" 2>"$ERR"; RC=$?; \
        printf '__HP102WCTL_RC__=%s\\n' "$RC"; \
        printf '__HP102WCTL_STDOUT_B64__=%s\\n' "$(base64 < "$OUT" | tr -d '\\n')"; \
        printf '__HP102WCTL_STDERR_B64__=%s\\n' "$(base64 < "$ERR" | tr -d '\\n')"
        """
    }

    static func parseEnvelope(_ envelope: String) throws -> HP102WCTLCommandResult {
        var rc: Int32?
        var stdoutB64: String?
        var stderrB64: String?

        for line in envelope.split(whereSeparator: \.isNewline) {
            let text = String(line)
            if text.hasPrefix("__HP102WCTL_RC__=") {
                let value = String(text.dropFirst("__HP102WCTL_RC__=".count))
                rc = Int32(value.trimmingCharacters(in: .whitespacesAndNewlines))
            } else if text.hasPrefix("__HP102WCTL_STDOUT_B64__=") {
                stdoutB64 = String(text.dropFirst("__HP102WCTL_STDOUT_B64__=".count))
            } else if text.hasPrefix("__HP102WCTL_STDERR_B64__=") {
                stderrB64 = String(text.dropFirst("__HP102WCTL_STDERR_B64__=".count))
            }
        }

        guard let rc, let stdoutB64, let stderrB64 else {
            throw HP102WCTLExecutionError.invalidJSONResponse("特权执行未返回预期 envelope")
        }
        guard let stdoutData = Data(base64Encoded: stdoutB64, options: []),
              let stderrData = Data(base64Encoded: stderrB64, options: []),
              let stdout = String(data: stdoutData, encoding: .utf8),
              let stderr = String(data: stderrData, encoding: .utf8) else {
            throw HP102WCTLExecutionError.invalidUTF8Output
        }

        return HP102WCTLCommandResult(exitCode: rc, stdout: stdout, stderr: stderr)
    }

    private static func isUserCancellation(code: Int, message: String) -> Bool {
        code == -128 || message.localizedCaseInsensitiveContains("cancel")
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func appleScriptEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
