import Carbon
import Testing
@testable import RufEtchCore

@Test func mapsTimeZonesWithIcu() {
    #expect(RegionalSettings.windowsTimeZone(ianaIdentifier: "Asia/Jakarta") == "SE Asia Standard Time")
    #expect(RegionalSettings.windowsTimeZone(ianaIdentifier: "Europe/London") == "GMT Standard Time")
    #expect(RegionalSettings.windowsTimeZone(ianaIdentifier: "America/New_York") == "Eastern Standard Time")
    #expect(RegionalSettings.windowsTimeZone(ianaIdentifier: "Bogus/Zone") == nil)
}

@Test func mapsLocaleIdentifiers() {
    #expect(RegionalSettings.windowsLocaleName(identifier: "en_ID") == "en-ID")
    #expect(RegionalSettings.windowsLocaleName(identifier: "id_ID") == "id-ID")
    #expect(RegionalSettings.windowsLocaleName(identifier: "en-GB") == "en-GB")
    #expect(RegionalSettings.windowsLocaleName(identifier: "zh_Hans_CN") == "zh-CN")
    #expect(RegionalSettings.windowsLocaleName(identifier: "sr_Latn_RS") == "sr-Latn-RS")
    #expect(RegionalSettings.windowsLocaleName(identifier: "de_DE@calendar=gregorian") == "de-DE")
    #expect(RegionalSettings.windowsLocaleName(identifier: "en") == nil)
    #expect(RegionalSettings.windowsLocaleName(identifier: "de_ID") == nil)
    #expect(RegionalSettings.windowsLocaleName(identifier: "ja_US") == nil)
}

@Test func mapsKeyboardLayouts() {
    #expect(RegionalSettings.inputLocale(forKeyboardLayout: "com.apple.keylayout.ABC") == "0409:00000409")
    #expect(RegionalSettings.inputLocale(forKeyboardLayout: "com.apple.keylayout.US") == "0409:00000409")
    #expect(RegionalSettings.inputLocale(forKeyboardLayout: "com.apple.keylayout.British") == "0809:00000809")
    #expect(RegionalSettings.inputLocale(forKeyboardLayout: "com.apple.keylayout.German") == "0407:00000407")
    #expect(RegionalSettings.inputLocale(forKeyboardLayout: "com.apple.inputmethod.Kotoeri.Japanese") == nil)
}

@Test func keyboardTableUsesRealInputSourceIDs() throws {
    #expect(RegionalSettings.inputLocale(forKeyboardLayout: "com.apple.keylayout.SwissGerman") == "0807:00000807")
    #expect(RegionalSettings.inputLocale(forKeyboardLayout: "com.apple.keylayout.Russian") == "0419:00000419;0409:00000409")
    let list = try #require(TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource])
    let installed = Set(list.compactMap { source -> String? in
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    })
    try #require(installed.contains("com.apple.keylayout.ABC"))
    let missing = RegionalSettings.keyboards.keys.filter { !installed.contains("com.apple.keylayout." + $0) }
    #expect(missing.isEmpty, "not input sources: \(missing.sorted())")
}
