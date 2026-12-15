import Foundation

/// Builds the AppleScript used to run the helper as root (one admin prompt).
public enum AppleScript {
    /// A Swift string as an AppleScript string literal.
    public static func literal(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// `do shell script` with every argument shell-quoted by AppleScript itself.
    public static func shellScript(arguments: [String]) -> String {
        let command = arguments.map { "(quoted form of \(literal($0)))" }.joined(separator: " & \" \" & ")
        return "do shell script \(command)"
    }

    /// Same, run with administrator privileges (one password prompt).
    public static func adminShellScript(arguments: [String], prompt: String) -> String {
        shellScript(arguments: arguments) + " with prompt \(literal(prompt)) with administrator privileges"
    }
}
