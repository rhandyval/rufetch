import CoreGraphics

/// An sRGB colour, usable from SwiftUI and Core Graphics alike.
public struct BrandColor: Equatable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }

    public var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
}

/// RufEtch's colours, taken from the logo.
public enum Brand {
    public static let royal = BrandColor(hex: 0x1F63D6)
    /// The accent in dark mode, where royal is too dark to read.
    public static let royalDark = BrandColor(hex: 0x4C8DF0)
    public static let sky = BrandColor(hex: 0x56A8EA)
    public static let navy = BrandColor(hex: 0x0B2A5E)
    public static let success = BrandColor(hex: 0x2F9E62)
    public static let danger = BrandColor(hex: 0xD64545)

    public static func color(of tone: LogoMark.Tone) -> BrandColor {
        switch tone {
        case .sky: return sky
        case .royal: return royal
        case .navy: return navy
        }
    }
}
