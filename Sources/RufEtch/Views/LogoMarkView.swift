import RufEtchBrand
import SwiftUI

/// The RufEtch mark, from the same geometry as the app icon.
struct LogoMarkView: View {
    var body: some View {
        Canvas { context, size in
            for piece in LogoMark.pieces(in: CGRect(origin: .zero, size: size), flipped: true) {
                context.fill(Path(piece.path), with: .color(Color(Brand.color(of: piece.tone))))
            }
        }
        .accessibilityHidden(true)
    }
}
