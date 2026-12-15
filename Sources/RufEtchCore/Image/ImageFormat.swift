/// Container formats recognised by their first bytes (and, for Apple UDIF, their last 512).
public enum ImageFormat: String, Sendable {
    case raw, gzip, bzip2, xz, zip
    // Recognised only so they are refused instead of being flashed as if they were raw disks.
    case zstd, sevenZip, rar, lz4, qcow2, vhdx, vhd, udif, sparseImage

    /// Bytes of the file's start that `detect` needs.
    public static let headerLength = 8
    /// Bytes of the file's end that `detect` needs.
    public static let trailerLength = 512

    public static func detect(header: [UInt8], trailer: [UInt8] = []) -> ImageFormat {
        func starts(_ magic: [UInt8]) -> Bool { header.starts(with: magic) }
        func text(_ s: String) -> [UInt8] { Array(s.utf8) }
        // UDIF first: UDBZ/ULMO dmgs start with bzip2/xz data.
        if trailer.starts(with: text("koly")) { return .udif }
        if starts(text("sprs")) { return .sparseImage }
        if starts([0x1F, 0x8B]) { return .gzip }
        if starts([0x42, 0x5A, 0x68]) { return .bzip2 }
        if starts([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return .xz }
        if starts([0x50, 0x4B, 0x03, 0x04]) { return .zip }
        if starts([0x28, 0xB5, 0x2F, 0xFD]) { return .zstd }
        if starts([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return .sevenZip }
        if starts([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) { return .rar }
        if starts([0x04, 0x22, 0x4D, 0x18]) { return .lz4 }
        if starts([0x51, 0x46, 0x49, 0xFB]) { return .qcow2 }
        if starts(text("vhdxfile")) { return .vhdx }
        if starts(text("conectix")) { return .vhd }   // dynamic VHD; a fixed one has only the footer, at the end
        return .raw
    }

    /// Display name for formats that are refused; nil for supported ones.
    public var unsupportedName: String? {
        switch self {
        case .zstd: return "zstd"
        case .sevenZip: return "7z"
        case .rar: return "RAR"
        case .lz4: return "LZ4"
        case .qcow2: return "QCOW2"
        case .vhdx: return "VHDX"
        case .vhd: return "VHD"
        case .udif: return "Apple disk image (.dmg)"
        case .sparseImage: return "Apple sparse image"
        case .raw, .gzip, .bzip2, .xz, .zip: return nil
        }
    }
}
