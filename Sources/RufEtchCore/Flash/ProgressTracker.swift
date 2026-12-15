/// Turns raw byte counts into speed, fraction and time remaining.
public struct ProgressTracker {
    private var samples: [(time: Double, bytes: UInt64)] = []
    private let window: Double

    /// `window` is how many seconds of history the speed is averaged over.
    public init(window: Double = 5) {
        self.window = window
    }

    public mutating func reset() {
        samples.removeAll()
    }

    /// `fractionHint` is used when `bytesTotal` is unknown (e.g. compressed
    /// bytes consumed / compressed file size).
    public mutating func snapshot(phase: FlashPhase, bytesDone: UInt64, bytesTotal: UInt64?,
                                  fractionHint: Double?, now: Double, detail: String? = nil) -> ProgressSnapshot {
        samples.append((now, bytesDone))
        while samples.count > 2 && now - samples[1].time >= window { samples.removeFirst() }
        var speed = 0.0
        if let first = samples.first, now > first.time, bytesDone >= first.bytes {
            speed = Double(bytesDone - first.bytes) / (now - first.time)
        }
        let fraction: Double
        if let total = bytesTotal, total > 0 {
            fraction = min(1, Double(bytesDone) / Double(total))
        } else {
            fraction = min(1, max(0, fractionHint ?? 0))
        }
        var remaining: Double?
        if speed > 0 {
            if let total = bytesTotal {
                remaining = Double(total - min(total, bytesDone)) / speed
            } else if fraction > 0 {
                remaining = Double(bytesDone) * (1 - fraction) / fraction / speed
            }
        }
        return ProgressSnapshot(phase: phase, bytesDone: bytesDone, bytesTotal: bytesTotal,
                                fraction: fraction, bytesPerSecond: speed, secondsRemaining: remaining, detail: detail)
    }
}
