import CoreGraphics
import Testing
@testable import RufEtchBrand

private func bounds(_ pieces: [LogoMark.Piece]) -> CGRect {
    pieces.dropFirst().reduce(pieces[0].path.boundingBoxOfPath) { $0.union($1.path.boundingBoxOfPath) }
}

private func close(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.001 }

struct LogoMarkTests {
    @Test func fitsAndIsCentredInTheRect() {
        let rect = CGRect(x: 10, y: 20, width: 300, height: 200)
        let box = bounds(LogoMark.pieces(in: rect))
        #expect(rect.insetBy(dx: -0.001, dy: -0.001).contains(box))
        #expect(close(box.midX, rect.midX) && close(box.midY, rect.midY))
        #expect(close(box.width, rect.width) || close(box.height, rect.height))
    }

    @Test func keepsItsAspectRatio() {
        let square = bounds(LogoMark.pieces(in: CGRect(x: 0, y: 0, width: 1000, height: 1000)))
        let wide = bounds(LogoMark.pieces(in: CGRect(x: 0, y: 0, width: 4000, height: 100)))
        #expect(abs(square.width / square.height - wide.width / wide.height) < 0.0001)
    }

    @Test func leavesStepDownOntoTheBase() {
        let pieces = LogoMark.pieces(in: CGRect(x: 0, y: 0, width: 100, height: 100))
        #expect(pieces.map(\.tone) == [.sky, .royal, .navy])
        let lows = pieces.map { $0.path.boundingBoxOfPath.minY }
        #expect(lows[0] > lows[1] && lows[1] > lows[2])
    }

    @Test func flippedMirrorsTopToBottom() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        for (up, down) in zip(LogoMark.pieces(in: rect), LogoMark.pieces(in: rect, flipped: true)) {
            let a = up.path.boundingBoxOfPath, b = down.path.boundingBoxOfPath
            #expect(close(a.minX, b.minX) && close(a.minY, rect.height - b.maxY))
        }
    }

    @Test func brandColoursComeFromHex() {
        #expect(Brand.royal == BrandColor(red: 0x1F / 255, green: 0x63 / 255, blue: 0xD6 / 255))
        #expect(Brand.color(of: .navy) == Brand.navy)
    }
}
