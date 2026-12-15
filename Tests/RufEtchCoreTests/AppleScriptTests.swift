import Foundation
import Testing
@testable import RufEtchCore

@Test func escapesStringLiterals() {
    #expect(AppleScript.literal(#"a "b" \c"#) == #""a \"b\" \\c""#)
}

@Test func buildsAdminShellScript() {
    let script = AppleScript.adminShellScript(arguments: ["/My Apps/helper", "--job", "/tmp/j\"1.json"],
                                              prompt: "RufEtch needs to write to the drive.")
    #expect(script == #"do shell script (quoted form of "/My Apps/helper") & " " & (quoted form of "--job") & " " & (quoted form of "/tmp/j\"1.json") with prompt "RufEtch needs to write to the drive." with administrator privileges"#)
}

@Test func hostileArgumentsArriveIntact() throws {
    let hostile = "/tmp/a\"b\\c'd$(touch /tmp/rufetch-pwned)`e`;f é\tg"
    let outPath = NSTemporaryDirectory() + "rf-hostile-\(UUID().uuidString).out"
    defer { try? FileManager.default.removeItem(atPath: outPath) }
    try? FileManager.default.removeItem(atPath: "/tmp/rufetch-pwned")
    let script = AppleScript.shellScript(arguments: ["/bin/sh", "-c", "printf %s \"$1\" > \"$2\"", "sh", hostile, outPath])
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    // Script goes via stdin: Process.arguments are converted with fileSystemRepresentation,
    // which decomposes "é" and would corrupt the test input (not an AppleScript issue).
    p.arguments = ["-"]
    let stdin = Pipe()
    p.standardInput = stdin
    try p.run()
    stdin.fileHandleForWriting.write(Data(script.utf8))
    try stdin.fileHandleForWriting.close()
    p.waitUntilExit()
    #expect(p.terminationStatus == 0)
    #expect(try Data(contentsOf: URL(fileURLWithPath: outPath)) == Data(hostile.utf8))
    #expect(!FileManager.default.fileExists(atPath: "/tmp/rufetch-pwned"))
}
