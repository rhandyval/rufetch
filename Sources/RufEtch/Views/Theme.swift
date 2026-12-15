import AppKit
import RufEtchBrand
import RufEtchCore
import SwiftUI

extension Color {
    init(_ brand: BrandColor) { self.init(.sRGB, red: brand.red, green: brand.green, blue: brand.blue) }
}

extension NSColor {
    convenience init(_ brand: BrandColor) {
        self.init(srgbRed: brand.red, green: brand.green, blue: brand.blue, alpha: 1)
    }
}

/// Solid colours from the logo; no gradients.
enum Theme {
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(Brand.royalDark) : NSColor(Brand.royal)
    })
    static let success = Color(Brand.success)
    static let danger = Color(Brand.danger)
}

/// Flat panel used for the steps and status panels.
struct Card: ViewModifier {
    var highlighted = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        content
            .background(Color(nsColor: .controlBackgroundColor), in: shape)
            .overlay(shape.strokeBorder(highlighted ? Theme.accent : Color(nsColor: .separatorColor),
                                        lineWidth: highlighted ? 2 : 1))
    }
}

extension View {
    func card(highlighted: Bool = false) -> some View { modifier(Card(highlighted: highlighted)) }
}

/// The main action of a step or sheet: a solid accent button.
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 22)
            .padding(.vertical, 9)
            .background(shape.fill(isEnabled ? Theme.accent : Color.gray.opacity(0.35)))
            .overlay(shape.fill(Color.black.opacity(configuration.isPressed ? 0.15 : 0)))
    }
}

func formatBytes(_ n: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file)
}

func formatDuration(_ seconds: Double) -> String {
    let f = DateComponentsFormatter()
    f.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
    f.unitsStyle = .abbreviated
    return f.string(from: seconds) ?? "—"
}

func formatLabel(_ format: ImageFormat) -> String {
    switch format {
    case .raw: return "Disk image"
    case .gzip: return "gzip"
    case .bzip2: return "bzip2"
    case .xz: return "xz"
    case .zip: return "zip"
    default: return format.unsupportedName ?? format.rawValue
    }
}
