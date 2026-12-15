import Foundation

/// Rufus' "Windows User Experience" options.
public struct WindowsCustomization: Codable, Equatable, Sendable {
    /// Skip Windows 11's TPM 2.0, Secure Boot and 4 GB RAM checks.
    public var bypassRequirements = false
    /// Allow finishing setup without a Microsoft account or internet connection.
    public var bypassOnlineAccount = false
    /// Create this local administrator account (blank password, change forced at first logon).
    public var localAccount: String?
    public var regional: WindowsRegionalSettings?
    /// Answer the privacy questions with "no".
    public var disableDataCollection = false
    /// Stop Windows from turning on BitLocker device encryption by itself.
    public var disableBitLocker = false

    public init() {}
}

/// Builds `autounattend.xml` the way Rufus does. Like Rufus, it emits AcceptEula and HideEULAPage,
/// which accepts the Windows licence terms on the user's behalf.
public enum UnattendBuilder {
    static let reservedNames: Set<String> = [
        "administrator", "järjestelmänvalvoja", "administrateur", "rendszergazda", "administrador",
        "администратор", "administratör", "guest", "defaultaccount", "wdagutilityaccount",
        "helpassistant", "krbtgt", "local", "none", "system",
        "users", "administrators", "guests", "power users",
    ]
    static let invalidCharacters = Set(#"/\[]:;|=.,+*?<>%@&""#)

    /// A valid Windows local account name made from `name` (at most 20 characters), or nil.
    public static func accountName(_ name: String) -> String? {
        // Windows limits the name to 20 UTF-16 code units; control characters are invalid too.
        var mapped = ""
        var units = 0
        for scalar in name.trimmingCharacters(in: .whitespaces).unicodeScalars {
            let ch: Character = (scalar.value < 0x20 || invalidCharacters.contains(Character(scalar))) ? "_" : Character(scalar)
            let width = String(ch).utf16.count
            if units + width > 20 { break }
            mapped.append(ch)
            units += width
        }
        let cleaned = mapped.trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty, !reservedNames.contains(cleaned.lowercased()) else { return nil }
        return cleaned
    }

    /// The answer file, or nil when no option is selected.
    public static func xml(_ options: WindowsCustomization, architecture: WindowsArchitecture, uiLanguage: String?) -> String? {
        let account = options.localAccount.flatMap(accountName)
        let regional = options.regional.flatMap { $0.isEmpty ? nil : $0 }
        let shellSetup = options.disableDataCollection || account != nil || regional?.timeZone != nil
        let international = regional?.locale != nil || regional?.inputLocale != nil
        guard options.bypassRequirements || options.bypassOnlineAccount || shellSetup || international
                || options.disableBitLocker else { return nil }

        var x = Lines()
        x.raw(#"<?xml version="1.0" encoding="utf-8"?>"#)
        x.open("unattend", #"xmlns="urn:schemas-microsoft-com:unattend""#)
        if options.bypassRequirements {
            x.open("settings", #"pass="windowsPE""#)
            x.open("component", attributes("Microsoft-Windows-Setup", architecture))
            // WinPE insists on a product key element, even an empty one.
            x.open("UserData")
            x.element("AcceptEula", "true")
            x.open("ProductKey")
            x.empty("Key")
            x.close("ProductKey")
            x.close("UserData")
            x.open("RunSynchronous")
            for (i, name) in ["BypassTPMCheck", "BypassSecureBootCheck", "BypassRAMCheck"].enumerated() {
                x.open("RunSynchronousCommand", #"wcm:action="add""#)
                x.element("Order", "\(i + 1)")
                x.element("Path", #"reg add HKLM\SYSTEM\Setup\LabConfig /v "# + name + " /t REG_DWORD /d 1 /f")
                x.close("RunSynchronousCommand")
            }
            x.close("RunSynchronous")
            x.close("component")
            x.close("settings")
        }
        if options.bypassOnlineAccount {
            x.open("settings", #"pass="specialize""#)
            x.open("component", attributes("Microsoft-Windows-Deployment", architecture))
            x.open("RunSynchronous")
            x.open("RunSynchronousCommand", #"wcm:action="add""#)
            x.element("Order", "1")
            x.element("Path", #"reg add "HKLM\Software\Microsoft\Windows\CurrentVersion\OOBE" /v BypassNRO /t REG_DWORD /d 1 /f"#)
            x.close("RunSynchronousCommand")
            x.close("RunSynchronous")
            x.close("component")
            x.close("settings")
        }
        if shellSetup || international || options.disableBitLocker {
            x.open("settings", #"pass="oobeSystem""#)
            if shellSetup {
                x.open("component", attributes("Microsoft-Windows-Shell-Setup", architecture))
                if options.disableDataCollection {
                    x.open("OOBE")
                    x.element("HideEULAPage", "true")
                    x.element("ProtectYourPC", "3")
                    x.close("OOBE")
                }
                if let timeZone = regional?.timeZone { x.element("TimeZone", timeZone) }
                if let account {
                    x.open("UserAccounts")
                    x.open("LocalAccounts")
                    x.open("LocalAccount", #"wcm:action="add""#)
                    x.element("Name", account)
                    x.element("DisplayName", account)
                    x.element("Group", "Administrators;Power Users")
                    // An empty password, encoded as answer files expect (Base64 of UTF-16 "Password").
                    x.open("Password")
                    x.element("Value", "UABhAHMAcwB3AG8AcgBkAA==")
                    x.element("PlainText", "false")
                    x.close("Password")
                    x.close("LocalAccount")
                    x.close("LocalAccounts")
                    x.close("UserAccounts")
                    x.open("FirstLogonCommands")
                    let commands = ["net user \"\(account)\" /logonpasswordchg:yes", "net accounts /maxpwage:unlimited"]
                    for (i, command) in commands.enumerated() {
                        x.open("SynchronousCommand", #"wcm:action="add""#)
                        x.element("Order", "\(i + 1)")
                        x.element("CommandLine", command)
                        x.close("SynchronousCommand")
                    }
                    x.close("FirstLogonCommands")
                }
                x.close("component")
            }
            if international, let regional {
                x.open("component", attributes("Microsoft-Windows-International-Core", architecture))
                if let input = regional.inputLocale { x.element("InputLocale", input) }
                if let locale = regional.locale {
                    // The image's language is always installed; a Mac-only locale may not be.
                    x.element("SystemLocale", uiLanguage ?? locale)
                    x.element("UserLocale", locale)
                }
                // The image's own language: always installed, unlike this Mac's UI language.
                if let uiLanguage { x.element("UILanguage", uiLanguage) }
                x.close("component")
            }
            if options.disableBitLocker {
                x.open("component", attributes("Microsoft-Windows-SecureStartup-FilterDriver", architecture))
                x.element("PreventDeviceEncryption", "true")
                x.close("component")
                x.open("component", attributes("Microsoft-Windows-EnhancedStorage-Adm", architecture))
                x.element("TCGSecurityActivationDisabled", "1")
                x.close("component")
            }
            x.close("settings")
        }
        x.close("unattend")
        return x.text
    }

    static func attributes(_ name: String, _ architecture: WindowsArchitecture) -> String {
        #"name="\#(name)" processorArchitecture="\#(architecture.unattendName)" language="neutral" "#
            + #"xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" "#
            + #"xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" "#
            + #"publicKeyToken="31bf3856ad364e35" versionScope="nonSxS""#
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    /// Indented XML, one element per line.
    private struct Lines {
        private var lines: [String] = []
        private var depth = 0

        var indent: String { String(repeating: "  ", count: depth) }
        var text: String { lines.joined(separator: "\n") + "\n" }

        mutating func raw(_ line: String) { lines.append(line) }

        mutating func empty(_ tag: String) { lines.append(indent + "<\(tag) />") }

        mutating func open(_ tag: String, _ attributes: String = "") {
            lines.append(indent + "<\(tag)" + (attributes.isEmpty ? "" : " " + attributes) + ">")
            depth += 1
        }

        mutating func close(_ tag: String) {
            depth -= 1
            lines.append(indent + "</\(tag)>")
        }

        mutating func element(_ tag: String, _ value: String) {
            lines.append(indent + "<\(tag)>\(UnattendBuilder.escape(value))</\(tag)>")
        }
    }
}
