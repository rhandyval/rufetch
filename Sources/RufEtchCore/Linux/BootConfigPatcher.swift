import Foundation

/// Edits boot menu files as Rufus does (`fix_config` in iso.c): adds the kernel option that turns
/// persistence on, and points label-based lookups at the USB volume's label.
public enum BootConfigPatcher {
    /// First words of kernel command lines and label searches in GRUB, syslinux and systemd-boot files.
    static let labelTokens = ["options", "append", "linux", "linuxefi", "$linux", "search", "for"]

    /// Adds the persistence option to every GRUB `linux` line; nil when no line could be changed.
    public static func addPersistence(_ text: String, style: PersistencePlan.Style) -> String? {
        switch style {
        case .casper:
            // Older Ubuntu: "file=/cdrom/preseed/…"; Mint: "boot=casper"; Ubuntu 23.04 and later: neither.
            if let patched = replace(text, token: "linux", "file=/cdrom/preseed", with: "persistent file=/cdrom/preseed") {
                return replace(patched, token: "linux", "maybe-ubiquity", with: "", wholeWord: true) ?? patched
            }
            return replace(text, token: "linux", "boot=casper", with: "boot=casper persistent", wholeWord: true)
                ?? replace(text, token: "linux", "/casper/vmlinuz", with: "/casper/vmlinuz persistent", wholeWord: true)
        case .liveBoot:
            return replace(text, token: "linux", "boot=live", with: "boot=live persistence", wholeWord: true)
        }
    }

    /// Replaces the ISO's volume label with the USB label in kernel options and label searches
    /// (Fedora's root=live:CDLABEL=…, Arch's archisolabel=…). GRUB writes spaces as "\x20".
    public static func replaceLabel(_ text: String, isoLabel: String, usbLabel: String) -> String? {
        let old = isoLabel.replacingOccurrences(of: " ", with: "\\x20")
        let new = usbLabel.replacingOccurrences(of: " ", with: "\\x20")
        guard !old.isEmpty, old != new else { return nil }
        var result = text
        var changed = false
        for token in labelTokens {
            if let patched = replace(result, token: token, old, with: new) {
                result = patched
                changed = true
            }
        }
        return changed ? result : nil
    }

    /// Rufus' `replace_in_token_data`: on lines whose first word is `token` (any case) followed by a
    /// space or tab, replaces every `old` with `new`. `wholeWord` matches `old` only where a space, a tab
    /// or the end of the line follows it, so "/casper/vmlinuz" leaves "/casper/vmlinuz.efi" alone.
    /// Line endings are kept. Nil when nothing changed.
    static func replace(_ text: String, token: String, _ old: String, with new: String, wholeWord: Bool = false) -> String? {
        guard !old.isEmpty, old != new,
              let regex = try? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: old)
                                                   + (wholeWord ? "(?=[ \\t\\r]|$)" : "")) else { return nil }
        let template = NSRegularExpression.escapedTemplate(for: new)
        var changed = false
        let lines = text.components(separatedBy: "\n").map { line -> String in
            let body = line.drop { $0 == " " || $0 == "\t" }
            guard body.count > token.count, body.prefix(token.count).lowercased() == token.lowercased(),
                  let next = body.dropFirst(token.count).first, next == " " || next == "\t" else { return line }
            let ns = line as NSString
            let start = ns.length - (String(body) as NSString).length + (token as NSString).length
            let replaced = regex.stringByReplacingMatches(in: line, range: NSRange(location: start, length: ns.length - start),
                                                          withTemplate: template)
            if replaced != line { changed = true }
            return replaced
        }
        return changed ? lines.joined(separator: "\n") : nil
    }
}
