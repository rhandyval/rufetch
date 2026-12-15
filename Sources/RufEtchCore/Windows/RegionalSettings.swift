import CICU
import Foundation

/// Regional options copied from this Mac into a Windows answer file.
public struct WindowsRegionalSettings: Codable, Equatable, Sendable {
    /// Windows time zone ID, e.g. "SE Asia Standard Time".
    public var timeZone: String?
    /// Locale for formats and non-Unicode programs, e.g. "en-ID".
    public var locale: String?
    /// Keyboard as "language:layout", e.g. "0409:00000409".
    public var inputLocale: String?

    public init(timeZone: String?, locale: String?, inputLocale: String?) {
        self.timeZone = timeZone
        self.locale = locale
        self.inputLocale = inputLocale
    }

    public var isEmpty: Bool { timeZone == nil && locale == nil && inputLocale == nil }
}

public enum RegionalSettings {
    public static func windowsTimeZone(ianaIdentifier: String) -> String? {
        let id = Array(ianaIdentifier.utf16)
        var out = [UInt16](repeating: 0, count: 128)
        var status: Int32 = 0
        let length = ucal_getWindowsTimeZoneID(id, Int32(id.count), &out, Int32(out.count), &status)
        guard status <= 0, length > 0 else { return nil }
        return String(decoding: out.prefix(Int(length)), as: UTF16.self)
    }

    /// "en_ID" → "en-ID", "zh_Hans_CN" → "zh-CN", "sr_Latn_RS" → "sr-Latn-RS". Nil without a region.
    public static func windowsLocaleName(identifier: String) -> String? {
        let base = identifier.split(separator: "@").first.map(String.init) ?? identifier
        let parts = base.split(whereSeparator: { $0 == "_" || $0 == "-" }).map(String.init)
        guard let language = parts.first?.lowercased(), (2...3).contains(language.count),
              let region = parts.dropFirst().first(where: { $0.count == 2 && $0.allSatisfy(\.isLetter) })?.uppercased()
        else { return nil }
        let scriptPart = parts.dropFirst().first(where: { $0.count == 4 })
            .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
        // macOS allows pairs like de_ID that Windows has no locale for.
        let known = Locale.availableIdentifiers
        let withScript = scriptPart.map { "\(language)_\($0)_\(region)" }
        guard known.contains(withScript ?? "") || known.contains("\(language)_\(region)") else { return nil }
        // Windows names Chinese locales without a script (zh-CN).
        guard language != "zh", let scriptPart else { return "\(language)-\(region)" }
        return "\(language)-\(scriptPart)-\(region)"
    }

    /// Windows keyboard for a macOS keyboard layout input source ID, when there is a clear match.
    public static func inputLocale(forKeyboardLayout id: String) -> String? {
        guard id.hasPrefix("com.apple.keylayout.") else { return nil }
        return keyboards[String(id.dropFirst("com.apple.keylayout.".count))]
    }

    static let keyboards: [String: String] = [
        "US": "0409:00000409", "ABC": "0409:00000409", "USExtended": "0409:00000409",
        "USInternational-PC": "0409:00020409",
        "British": "0809:00000809", "British-PC": "0809:00000809",
        "German": "0407:00000407", "SwissGerman": "0807:00000807", "SwissFrench": "100c:0000100c",
        "Belgian": "080c:0000080c", "PolishPro": "0415:00000415", "Czech-QWERTY": "0405:00010405",
        "French": "040c:0000040c",
        "Spanish": "0c0a:0000040a", "Spanish-ISO": "0c0a:0000040a",
        "Italian": "0410:00000410", "Italian-Pro": "0410:00000410",
        "Portuguese": "0816:00000816", "Brazilian": "0416:00000416", "Brazilian-ABNT2": "0416:00010416",
        "Dutch": "0413:00000413", "Danish": "0406:00000406", "Norwegian": "0414:00000414",
        "Swedish": "041d:0000041d", "Swedish-Pro": "041d:0000041d", "Finnish": "040b:0000040b",
        "Russian": "0419:00000419;0409:00000409", "Czech": "0405:00000405", "Hungarian": "040e:0000040e",
        "Greek": "0408:00000408;0409:00000409", "Turkish-QWERTY-PC": "041f:0000041f",
    ]
}
