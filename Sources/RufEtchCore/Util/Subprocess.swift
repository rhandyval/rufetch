import Foundation

/// Runs a command-line tool with a deadline.
public enum Subprocess {
    public enum Outcome: Equatable, Sendable {
        /// stdout and stderr are captured separately.
        case exited(status: Int32, stdout: String, stderr: String)
        /// The tool outlived the timeout and was killed.
        case timedOut
    }

    /// Convenience for callers that only want to show whatever the tool printed.
    public static func combined(stdout: String, stderr: String) -> String {
        [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        let done = DispatchSemaphore(value: 0)
        func finish(_ d: Data) { lock.lock(); data = d; lock.unlock(); done.signal() }
        var output: Data { lock.lock(); defer { lock.unlock() }; return data }
    }

    /// Throws only if the tool cannot be started. `environment` replaces the inherited one when given.
    public static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval,
                           environment: [String: String]? = nil) throws -> Outcome {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        if let environment { p.environment = environment }
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        p.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        try p.run()
        // Drain the pipe while waiting so a chatty tool can never block on a full pipe.
        let outCollector = Collector(), errCollector = Collector()
        let outReader = outPipe.fileHandleForReading, errReader = errPipe.fileHandleForReading
        Thread.detachNewThread { outCollector.finish(outReader.readDataToEndOfFile()) }
        Thread.detachNewThread { errCollector.finish(errReader.readDataToEndOfFile()) }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                exited.wait()
            }
            return .timedOut
        }
        _ = outCollector.done.wait(timeout: .now() + 2)
        _ = errCollector.done.wait(timeout: .now() + 2)
        return .exited(status: p.terminationStatus,
                       stdout: String(decoding: outCollector.output, as: UTF8.self),
                       stderr: String(decoding: errCollector.output, as: UTF8.self))
    }
}
