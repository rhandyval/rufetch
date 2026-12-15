import Testing
@testable import RufEtchCore

private let mb: UInt64 = 1_000_000

@Test func knownTotal() {
    var t = ProgressTracker()
    _ = t.snapshot(phase: .writing, bytesDone: 0, bytesTotal: 100 * mb, fractionHint: nil, now: 0)
    let s = t.snapshot(phase: .writing, bytesDone: 10 * mb, bytesTotal: 100 * mb, fractionHint: nil, now: 1)
    #expect(s.bytesPerSecond == 10_000_000)
    #expect(s.fraction == 0.1)
    #expect(s.secondsRemaining == 9)
}

@Test func unknownTotalUsesHint() {
    var t = ProgressTracker()
    _ = t.snapshot(phase: .writing, bytesDone: 0, bytesTotal: nil, fractionHint: 0, now: 0)
    let s = t.snapshot(phase: .writing, bytesDone: 50 * mb, bytesTotal: nil, fractionHint: 0.25, now: 5)
    #expect(s.fraction == 0.25)
    #expect(s.bytesPerSecond == 10_000_000)
    #expect(s.secondsRemaining == 15)   // 150 MB left at 10 MB/s
}

@Test func speedUsesRecentWindow() {
    var t = ProgressTracker(window: 5)
    _ = t.snapshot(phase: .writing, bytesDone: 0, bytesTotal: nil, fractionHint: nil, now: 0)
    _ = t.snapshot(phase: .writing, bytesDone: 100, bytesTotal: nil, fractionHint: nil, now: 1)
    let s = t.snapshot(phase: .writing, bytesDone: 1_000, bytesTotal: nil, fractionHint: nil, now: 10)
    #expect(s.bytesPerSecond == 100)
    #expect(s.secondsRemaining == nil)
}

@Test func resetStartsFreshForNewPhase() {
    var t = ProgressTracker()
    _ = t.snapshot(phase: .writing, bytesDone: 0, bytesTotal: 10, fractionHint: nil, now: 0)
    _ = t.snapshot(phase: .writing, bytesDone: 10, bytesTotal: 10, fractionHint: nil, now: 1)
    t.reset()
    let s = t.snapshot(phase: .verifying, bytesDone: 0, bytesTotal: 10, fractionHint: nil, now: 2)
    #expect(s.phase == .verifying && s.fraction == 0 && s.bytesPerSecond == 0)
}
