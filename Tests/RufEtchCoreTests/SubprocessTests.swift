import Foundation
import Testing
@testable import RufEtchCore

@Test func subprocessCapturesOutputAndStatus() throws {
    let outcome = try Subprocess.run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"], timeout: 10)
    guard case .exited(let status, let stdout, let stderr) = outcome else { Issue.record("got \(outcome)"); return }
    #expect(status == 3)
    #expect(stdout == "out\n" && stderr == "err\n")
}

@Test func subprocessTimesOutAndTerminates() throws {
    let started = Date()
    let outcome = try Subprocess.run("/bin/sleep", ["30"], timeout: 0.5)
    #expect(outcome == .timedOut)
    #expect(Date().timeIntervalSince(started) < 10)
}

@Test func subprocessMissingToolThrows() {
    #expect(throws: (any Error).self) { try Subprocess.run("/nonexistent/tool", [], timeout: 1) }
}

@Test func stderrNoiseDoesNotBreakPlistParsing() throws {
    let dir = try TestDir()
    let plist = #"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>ParentWholeDisk</key><string>disk3</string></dict></plist>"#
    try plist.write(toFile: dir.path("info.plist"), atomically: true, encoding: .utf8)
    let outcome = try Subprocess.run("/bin/sh", ["-c", "echo noise >&2; cat \"$1\"", "sh", dir.path("info.plist")], timeout: 10)
    guard case .exited(_, let stdout, let stderr) = outcome else { Issue.record("got \(outcome)"); return }
    #expect(stderr == "noise\n")
    #expect(SystemDisks.parse(infoPlist: Data(stdout.utf8)) == ["disk3"])
}

@Test func subprocessCanReplaceTheEnvironment() throws {
    let outcome = try Subprocess.run("/usr/bin/env", [], timeout: 10, environment: ["RUFETCH_X": "1"])
    #expect(outcome == .exited(status: 0, stdout: "RUFETCH_X=1\n", stderr: ""))
}
