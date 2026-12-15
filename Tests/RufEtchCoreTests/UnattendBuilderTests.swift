import Foundation
import Testing
@testable import RufEtchCore

private func parse(_ xml: String) throws -> XMLDocument { try XMLDocument(xmlString: xml, options: []) }

private func nodes(_ doc: XMLDocument, _ name: String) throws -> [XMLNode] {
    try doc.nodes(forXPath: "//*[local-name()='\(name)']")
}

@Test func nothingSelectedMeansNoFile() {
    #expect(UnattendBuilder.xml(WindowsCustomization(), architecture: .x64, uiLanguage: "en-US") == nil)
}

@Test func everyOptionProducesTheRightSettings() throws {
    var options = WindowsCustomization()
    options.bypassRequirements = true
    options.bypassOnlineAccount = true
    options.localAccount = "alex"
    options.regional = WindowsRegionalSettings(timeZone: "SE Asia Standard Time", locale: "en-ID", inputLocale: "0409:00000409")
    options.disableDataCollection = true
    options.disableBitLocker = true
    let xml = try #require(UnattendBuilder.xml(options, architecture: .x64, uiLanguage: "en-US"))
    let doc = try parse(xml)
    #expect(doc.rootElement()?.uri == "urn:schemas-microsoft-com:unattend")

    func pass(_ pass: String, _ component: String? = nil, _ tail: String) -> String {
        let c = component.map { "/*[local-name()='component'][@name='\($0)']" } ?? ""
        return "/*[local-name()='unattend']/*[local-name()='settings'][@pass='\(pass)']\(c)" + tail
    }
    func values(_ xpath: String) throws -> [String] { try doc.nodes(forXPath: xpath).compactMap(\.stringValue) }
    let shell = "Microsoft-Windows-Shell-Setup"
    #expect(try values(pass("oobeSystem", shell, "/*[local-name()='TimeZone']")) == ["SE Asia Standard Time"])
    let account = pass("oobeSystem", shell, "/*[local-name()='UserAccounts']/*[local-name()='LocalAccounts']/*[local-name()='LocalAccount']")
    #expect(try values(account + "/*[local-name()='Name']") == ["alex"])
    #expect(try values(account + "/*[local-name()='DisplayName']") == ["alex"])
    #expect(try values(account + "/*[local-name()='Group']") == ["Administrators;Power Users"])
    #expect(try values(account + "/*[local-name()='Password']/*[local-name()='Value']") == ["UABhAHMAcwB3AG8AcgBkAA=="])
    #expect(try values(account + "/*[local-name()='Password']/*[local-name()='PlainText']") == ["false"])
    #expect(try values(pass("oobeSystem", shell, "/*[local-name()='OOBE']/*[local-name()='HideEULAPage']")) == ["true"])
    #expect(try values(pass("specialize", "Microsoft-Windows-Deployment",
                            "//*[local-name()='Path']")).contains { $0.contains("BypassNRO") })

    #expect(try nodes(doc, "settings").compactMap { ($0 as? XMLElement)?.attribute(forName: "pass")?.stringValue }
            == ["windowsPE", "specialize", "oobeSystem"])
    let paths = try nodes(doc, "Path").compactMap(\.stringValue)
    #expect(paths.contains(#"reg add HKLM\SYSTEM\Setup\LabConfig /v BypassTPMCheck /t REG_DWORD /d 1 /f"#))
    #expect(paths.contains { $0.contains("BypassSecureBootCheck") })
    #expect(paths.contains { $0.contains("BypassRAMCheck") })
    #expect(paths.contains { $0.contains("BypassNRO") })
    #expect(try nodes(doc, "AcceptEula").first?.stringValue == "true")
    #expect(try nodes(doc, "ProtectYourPC").first?.stringValue == "3")
    #expect(try nodes(doc, "TimeZone").first?.stringValue == "SE Asia Standard Time")
    #expect(try nodes(doc, "Name").first?.stringValue == "alex")
    #expect(try nodes(doc, "CommandLine").compactMap(\.stringValue)
            == [#"net user "alex" /logonpasswordchg:yes"#, "net accounts /maxpwage:unlimited"])
    #expect(try nodes(doc, "InputLocale").first?.stringValue == "0409:00000409")
    #expect(try nodes(doc, "UserLocale").first?.stringValue == "en-ID")
    #expect(try nodes(doc, "SystemLocale").first?.stringValue == "en-US")
    #expect(try nodes(doc, "UILanguage").first?.stringValue == "en-US")
    #expect(try nodes(doc, "PreventDeviceEncryption").first?.stringValue == "true")
    #expect(try nodes(doc, "TCGSecurityActivationDisabled").first?.stringValue == "1")
    let archs = try nodes(doc, "component").compactMap { ($0 as? XMLElement)?.attribute(forName: "processorArchitecture")?.stringValue }
    #expect(archs.count == 6)
    #expect(Set(archs) == ["amd64"])
}

@Test func onlyRequestedPassesAppear() throws {
    var options = WindowsCustomization()
    options.disableBitLocker = true
    let xml = try #require(UnattendBuilder.xml(options, architecture: .arm64, uiLanguage: nil))
    let doc = try parse(xml)
    #expect(try nodes(doc, "settings").count == 1)
    #expect(try nodes(doc, "component").count == 2)
    #expect(xml.contains(#"processorArchitecture="arm64""#))
    #expect(!xml.contains("Microsoft-Windows-Shell-Setup"))
}

@Test func accountNamesAreSanitisedAndEscaped() throws {
    #expect(UnattendBuilder.accountName("John Doe") == "John Doe")
    #expect(UnattendBuilder.accountName("a/b:c") == "a_b_c")
    #expect(UnattendBuilder.accountName("Administrator") == nil)
    #expect(UnattendBuilder.accountName("   ") == nil)
    #expect(UnattendBuilder.accountName(String(repeating: "x", count: 30))?.count == 20)

    var options = WindowsCustomization()
    options.localAccount = "O'Brien"
    let xml = try #require(UnattendBuilder.xml(options, architecture: .x64, uiLanguage: nil))
    #expect(xml.contains("O&apos;Brien"))
    #expect(try nodes(parse(xml), "Name").first?.stringValue == "O'Brien")
    #expect(UnattendBuilder.accountName("Tom & Jerry") == "Tom _ Jerry")
    #expect(UnattendBuilder.accountName("a\u{01}b\tc") == "a_b_c")
    let emoji = UnattendBuilder.accountName(String(repeating: "😀", count: 15))
    #expect(emoji?.utf16.count == 20)
    #expect(emoji?.count == 10)
    for reserved in ["Users", "administrators", "GUESTS", "Power Users"] {
        #expect(UnattendBuilder.accountName(reserved) == nil)
    }
}
