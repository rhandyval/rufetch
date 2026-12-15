import Foundation

public enum FlashPhase: String, Codable, Sendable {
    case preparing, formatting, writing, copying, verifying, finishing
}

public struct ProgressSnapshot: Codable, Equatable, Sendable {
    public var phase: FlashPhase
    public var bytesDone: UInt64
    /// Nil when the image size is unknown up front (e.g. gzip).
    public var bytesTotal: UInt64?
    /// Best estimate of overall completion of the current phase, 0...1.
    public var fraction: Double
    public var bytesPerSecond: Double
    public var secondsRemaining: Double?
    /// What is happening right now, e.g. a file name. Optional so older encodings still decode.
    public var detail: String?

    public init(phase: FlashPhase, bytesDone: UInt64, bytesTotal: UInt64?, fraction: Double,
                bytesPerSecond: Double, secondsRemaining: Double?, detail: String? = nil) {
        self.phase = phase
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.fraction = fraction
        self.bytesPerSecond = bytesPerSecond
        self.secondsRemaining = secondsRemaining
        self.detail = detail
    }
}

/// Helper → app.
public enum HelperEvent: Codable, Equatable, Sendable {
    case progress(ProgressSnapshot)
    case log(String)
    case targetFailed(bsdName: String, message: String)
    /// `verified` is true only when read-back verification ran and passed.
    case done(sha256: String, bytesWritten: UInt64, failedTargets: [String], verified: Bool)
    case failed(message: String)
    /// End of a `prepareDrive` job: the partition that was formatted, e.g. "disk4s1".
    case prepared(volume: String)
}

/// App → helper.
public enum AppCommand: Codable, Equatable, Sendable {
    /// First message after connecting: the job to run (the image fd travels as SCM_RIGHTS).
    case start(JobSpec)
    case cancel
}
