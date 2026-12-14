import Foundation

protocol HP102WCTLProcessRunning: Sendable {
    func run(cliPath: String, arguments: [String]) async throws -> HP102WCTLCommandResult
}

struct HP102WCTLSystemProcessRunner: HP102WCTLProcessRunning, Sendable {
    func run(cliPath: String, arguments: [String]) async throws -> HP102WCTLCommandResult {
        // Blocking pipe reads and `Process.waitUntilExit()` are not allowed in
        // an async context, so run them on a dedicated queue and bridge back
        // through a continuation.
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try Self.execute(cliPath: cliPath, arguments: arguments)
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func execute(cliPath: String, arguments: [String]) throws -> HP102WCTLCommandResult {
        let process = Process()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: cliPath)
        process.arguments = arguments
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw HP102WCTLExecutionError.processLaunchFailed(error.localizedDescription)
        }

        // Both pipes must be drained while the child is still running. Reading
        // only after `waitUntilExit()` deadlocks as soon as either stream fills
        // the pipe buffer (about 64 KiB on macOS): the child blocks writing,
        // the parent blocks waiting for exit. Read each stream on its own queue
        // so a full stderr cannot stall stdout either.
        let collector = PipeCollector()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            collector.setStdout(data)
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            collector.setStderr(data)
            group.leave()
        }
        group.wait()
        process.waitUntilExit()

        guard let stdout = String(data: collector.stdoutData, encoding: .utf8),
              let stderr = String(data: collector.stderrData, encoding: .utf8) else {
            throw HP102WCTLExecutionError.invalidUTF8Output
        }
        return HP102WCTLCommandResult(
            exitCode: process.terminationStatus,
            stdout: stdout,
            stderr: stderr
        )
    }
}

/// Collects pipe output written from two drain queues.
private final class PipeCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()

    var stdoutData: Data {
        lock.lock(); defer { lock.unlock() }
        return stdout
    }

    var stderrData: Data {
        lock.lock(); defer { lock.unlock() }
        return stderr
    }

    func setStdout(_ data: Data) {
        lock.lock(); stdout = data; lock.unlock()
    }

    func setStderr(_ data: Data) {
        lock.lock(); stderr = data; lock.unlock()
    }
}
