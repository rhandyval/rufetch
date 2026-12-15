import Foundation
import RufEtchCore

/// Cancels a running Windows job: before the helper starts, while it runs, and while files are copied.
final class JobControl: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var session: HelperSession?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = session
        lock.unlock()
        current?.cancel()
    }

    func attach(_ newSession: HelperSession?) {
        lock.lock()
        session = newSession
        let alreadyCancelled = cancelled
        lock.unlock()
        if alreadyCancelled { newSession?.cancel() }
    }
}

/// The user dismissed the password prompt (or cancelled before the helper started).
struct PromptCancelled: Error {}

struct HelperFailure: Error, CustomStringConvertible {
    let description: String
}

enum HelperPreparation {
    /// Runs a `prepareDrive` job in the privileged helper and waits for it. Call off the main thread.
    static func run(plan: DrivePlan, target: DriveIdentity, imagePath: String, helperPath: String,
                    control: JobControl, onEvent: @escaping (HelperEvent) -> Void) throws -> String {
        let job = JobSpec(operation: .prepareDrive(plan), targets: [target], verify: false,
                          ejectOnSuccess: false, allowVirtualTargets: false)
        let finished = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var outcome: Result<String, Error>?
        var exitStatus: Int32 = 0
        var exitMessage = ""
        var heardFromHelper = false
        let session = try HelperSession(
            job: job, imagePath: imagePath, helperPath: helperPath,
            onEvent: { event in
                lock.lock()
                heardFromHelper = true
                switch event {
                case .prepared(let volume): outcome = .success(volume)
                case .failed(let message): outcome = .failure(HelperFailure(description: message))
                default: break
                }
                lock.unlock()
                onEvent(event)
            },
            onExit: { status, stderr in
                lock.lock()
                exitStatus = status
                exitMessage = stderr
                lock.unlock()
                finished.signal()
            })
        control.attach(session)
        finished.wait()
        control.attach(nil)
        lock.lock()
        defer { lock.unlock() }
        if let outcome { return try outcome.get() }
        // Once the helper has started it may have changed the drive, so a cancel is no longer a no-op.
        if control.isCancelled && heardFromHelper { throw FlashError.cancelled }
        if control.isCancelled || HelperSession.userCancelledPrompt(exitMessage) { throw PromptCancelled() }
        let detail = exitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        throw HelperFailure(description: "The helper stopped unexpectedly (\(exitStatus))." + (detail.isEmpty ? "" : " \(detail)"))
    }
}
