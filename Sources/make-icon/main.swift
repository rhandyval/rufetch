import CoreGraphics
import Foundation
import ImageIO
import RufEtchBrand
import UniformTypeIdentifiers

// Writes AppIcon.iconset for iconutil: the RufEtch mark on the macOS icon grid, at every size an .icns holds.
// Usage: make-icon <AppIcon.iconset>

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("make-icon: \(message)\n".utf8))
    exit(1)
}

/// On the 1024 grid: a white rounded square 824 across (corner radius 185) with a soft shadow, and the
/// mark fitted into 560, centred.
func render(pixels: Int) -> CGImage {
    guard let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fail("no bitmap context") }
    let k = CGFloat(pixels) / 1024
    ctx.scaleBy(x: k, y: k)
    ctx.saveGState()
    // Shadow offsets and blur are in device pixels, not scaled by the transform.
    ctx.setShadow(offset: CGSize(width: 0, height: -12 * k), blur: 28 * k, color: CGColor(gray: 0, alpha: 0.3))
    ctx.addPath(CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                       cornerWidth: 185, cornerHeight: 185, transform: nil))
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()
    for piece in LogoMark.pieces(in: CGRect(x: 232, y: 232, width: 560, height: 560)) {
        ctx.addPath(piece.path)
        ctx.setFillColor(Brand.color(of: piece.tone).cgColor)
        ctx.fillPath()
    }
    guard let image = ctx.makeImage() else { fail("cannot render \(pixels) px") }
    return image
}

guard CommandLine.arguments.count == 2 else { fail("usage: make-icon <AppIcon.iconset>") }
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
do {
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
} catch {
    fail("\(output.path): \(error.localizedDescription)")
}
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let url = output.appendingPathComponent("icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png")
        guard let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            fail("cannot create \(url.path)")
        }
        CGImageDestinationAddImage(file, render(pixels: points * scale), nil)
        guard CGImageDestinationFinalize(file) else { fail("cannot write \(url.path)") }
    }
}
