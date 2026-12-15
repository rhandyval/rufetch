import CoreGraphics

/// The RufEtch mark ("Stream"): two leaves stepping down onto a wide base, like data streaming onto a
/// drive. A leaf is a slanted parallelogram with nearly sharp acute corners and round obtuse ones.
public enum LogoMark {
    public enum Tone: Sendable { case sky, royal, navy }

    public struct Piece {
        public let path: CGPath
        public let tone: Tone
    }

    struct Leaf {
        let x, y, width, height: CGFloat
        /// How far the top edge is shifted right of the bottom one.
        let slant: CGFloat
        let round: CGFloat
        let tone: Tone
    }

    /// In design units, y up; back to front.
    static let leaves = [
        Leaf(x: 330, y: 610, width: 200, height: 160, slant: 110, round: 56, tone: .sky),
        Leaf(x: 440, y: 420, width: 200, height: 160, slant: 110, round: 56, tone: .royal),
        Leaf(x: 250, y: 250, width: 500, height: 120, slant: 70, round: 46, tone: .navy),
    ]
    static let sharpRadius: CGFloat = 5

    /// The pieces scaled to fit `rect` (aspect kept) and centred in it. `flipped` is for y-down
    /// coordinates, as in SwiftUI.
    public static func pieces(in rect: CGRect, flipped: Bool = false) -> [Piece] {
        let paths = leaves.map(path(of:))
        let box = paths.dropFirst().reduce(paths[0].boundingBoxOfPath) { $0.union($1.boundingBoxOfPath) }
        let scale = min(rect.width / box.width, rect.height / box.height)
        var transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .scaledBy(x: scale, y: flipped ? -scale : scale)
            .translatedBy(x: -box.midX, y: -box.midY)
        return zip(paths, leaves).map { Piece(path: $0.copy(using: &transform)!, tone: $1.tone) }
    }

    static func path(of leaf: Leaf) -> CGPath {
        let corners = [CGPoint(x: leaf.x, y: leaf.y), CGPoint(x: leaf.x + leaf.width, y: leaf.y),
                       CGPoint(x: leaf.x + leaf.width + leaf.slant, y: leaf.y + leaf.height),
                       CGPoint(x: leaf.x + leaf.slant, y: leaf.y + leaf.height)]
        // The top edge leans right, so the bottom-left and top-right corners are the acute ones.
        let radii = [sharpRadius, leaf.round, sharpRadius, leaf.round]
        let path = CGMutablePath()
        path.move(to: CGPoint(x: (corners[0].x + corners[3].x) / 2, y: (corners[0].y + corners[3].y) / 2))
        for i in 0..<4 {
            path.addArc(tangent1End: corners[i], tangent2End: corners[(i + 1) % 4], radius: radii[i])
        }
        path.closeSubpath()
        return path
    }
}
