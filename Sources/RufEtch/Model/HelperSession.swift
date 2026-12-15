import Foundation
import RufEtchCore

struct HelperSessionError: Error, CustomStringConvertible {
    let description: String
}

/// Runs one job in the privileged helper: opens the image as the user, listens
/// on a socket, and launches the helper through the macOS admin prompt. The
/// image descriptor and job travel over the socket; no job file exists.
final class HelperSession {
    private let server: HelperServer
    private let process = Process()
    private let lock = NSLock()
    private var connected = false

    /// `onEvent` runs on a background thread for every helper event.
    /// `onExit(status, stderr)` runs once after the helper exited and all its
    /// events were delivered.
    init(job: JobSpec, imagePath: String, helperPath: String, onEvent: @escaping (HelperEvent) -> Void,
         onExit: @escaping (Int32, String) -> Void) throws {
        let fd = open(imagePath, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            throw HelperSessionError(description: "Could not open the image: \(String(cString: strerror(errno)))")
        }
        let server: HelperServer
        do {
            server = try HelperServer(socketPath: HelperServer.makeSocketPath())
        } catch {
            Darwin.close(fd)   // never handed over to a server
            throw error
        }
        self.server = server
        let socketClosed = DispatchSemaphore(value: 0)
        // The server owns `fd` from here on and closes it after the greeting (or when it closes).
        server.start(greeting: .start(job), passing: fd, onEvent: { [weak self] event in
            self?.markConnected()
            onEvent(event)
        }, onClose: { socketClosed.signal() })

        let script = AppleScript.adminShellScript(
            arguments: [helperPath, "--socket", server.socketPath],
            prompt: "RufEtch needs administrator access to write to the selected drive.")
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        // Script goes over stdin: Process.arguments NFD-normalises non-ASCII text.
        process.arguments = ["-"]
        let stdin = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardError = stderr
        process.standardOutput = Pipe()
        process.terminationHandler = { [server, weak self] proc in
            let text = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            DispatchQueue.global().async {
                if self?.isConnected == true { _ = socketClosed.wait(timeout: .now() + 2) }
                server.close()
                onExit(proc.terminationStatus, text)
            }
        }
        do {
            try process.run()
        } catch {
            server.close()
            throw error
        }
        try? stdin.fileHandleForWriting.write(contentsOf: Data(script.utf8))
        try? stdin.fileHandleForWriting.close()
    }

    private func markConnected() { lock.lock(); connected = true; lock.unlock() }
    private var isConnected: Bool { lock.lock(); defer { lock.unlock() }; return connected }

    /// Before the helper connects there is nobody to tell: stop osascript (dismisses the prompt).
    func cancel() {
        if isConnected { server.send(.cancel) } else if process.isRunning { process.terminate() }
    }

    /// osascript reports error -128 when the user cancels the password prompt.
    static func userCancelledPrompt(_ stderr: String) -> Bool {
        stderr.contains("(-128)")
    }
}
