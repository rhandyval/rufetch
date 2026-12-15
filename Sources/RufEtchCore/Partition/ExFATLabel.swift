import Foundation

public enum ExFAT {
    /// A label exFAT can hold: at most 11 UTF-16 units, no control characters or "*/:<>?\|; case is kept.
    public static func label(from name: String, fallback: String = "USB") -> String {
        let forbidden = Set("\"*/:<>?\\|")
        var label = ""
        for character in name where !forbidden.contains(character) && !character.unicodeScalars.contains(where: { $0.value < 0x20 }) {
            guard label.utf16.count + String(character).utf16.count <= 11 else { break }
            label.append(character)
        }
        label = label.trimmingCharacters(in: .whitespaces)
        return label.isEmpty ? fallback : label
    }
}
