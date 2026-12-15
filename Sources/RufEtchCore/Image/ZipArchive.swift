import Foundation

/// Reads a ZIP (including Zip64) central directory and opens the disk image
/// inside, the way Etcher does: first preference is a file with an image
/// extension, otherwise the largest file.
public struct ZipArchive {
    public struct Entry: Equatable, Sendable {
        public var name: String
        public var method: UInt16
        public var flags: UInt16
        public var crc32: UInt32
        public var compressedSize: UInt64
        public var uncompressedSize: UInt64
        public var localHeaderOffset: UInt64
        public var isDirectory: Bool { name.hasSuffix("/") }
    }

    public static let imageExtensions: Set<String> = ["img", "iso", "bin", "raw", "dsk", "hddimg", "sdcard"]

    public let path: String
    public let entries: [Entry]

    public init(path: String) throws {
        self.path = path
        let file = try RandomAccessFile(path: path)
        entries = try ZipArchive.readCentralDirectory(file)
    }

    public func imageEntry() throws -> Entry {
        let files = entries.filter { !$0.isDirectory && !$0.name.hasPrefix("__MACOSX/") }
        let images = files.filter {
            ZipArchive.imageExtensions.contains(($0.name as NSString).pathExtension.lowercased())
        }
        let pool = images.isEmpty ? files : images
        guard let best = pool.max(by: { $0.uncompressedSize < $1.uncompressedSize }) else {
            throw ImageError.noImageInArchive
        }
        return best
    }

    public func openImage() throws -> ImageReader {
        let entry = try imageEntry()
        if entry.flags & 1 != 0 { throw ImageError.unsupported("encrypted zip entry") }
        let file = try RandomAccessFile(path: path)
        let local = try file.bytes(at: entry.localHeaderOffset, count: 30)
        guard le32(local, 0) == 0x0403_4B50 else { throw ImageError.corrupt("bad zip local header") }
        let dataStart = entry.localHeaderOffset + 30 + UInt64(le16(local, 26)) + UInt64(le16(local, 28))
        guard dataStart <= file.size, entry.compressedSize <= file.size - dataStart else {
            throw ImageError.corrupt("zip entry extends past the end of the file")
        }
        let raw = try FileImageReader(path: path, offset: dataStart, length: entry.compressedSize)
        switch entry.method {
        case 0:
            return ChecksumReader(inner: raw, expectedCRC: entry.crc32, expectedSize: entry.uncompressedSize)
        case 8:
            let decoded = DecodingReader(source: raw, codec: try ZlibCodec(windowBits: -15),
                                         uncompressedSize: entry.uncompressedSize)
            return ChecksumReader(inner: decoded, expectedCRC: entry.crc32, expectedSize: entry.uncompressedSize)
        default:
            throw ImageError.unsupported("zip compression method \(entry.method)")
        }
    }

    private static func readCentralDirectory(_ file: RandomAccessFile) throws -> [Entry] {
        let tailCount = Int(min(file.size, 65_557))
        guard tailCount >= 22 else { throw ImageError.corrupt("not a zip archive") }
        let tailStart = file.size - UInt64(tailCount)
        let tail = try file.bytes(at: tailStart, count: tailCount)
        guard let eocd = stride(from: tailCount - 22, through: 0, by: -1)
                .first(where: { le32(tail, $0) == 0x0605_4B50 }) else {
            throw ImageError.corrupt("not a zip archive")
        }
        var count = UInt64(le16(tail, eocd + 10))
        var cdSize = UInt64(le32(tail, eocd + 12))
        var cdOffset = UInt64(le32(tail, eocd + 16))
        if eocd >= 20, le32(tail, eocd - 20) == 0x0706_4B50 {
            let zip64Offset = le64(tail, eocd - 20 + 8)
            let record = try file.bytes(at: zip64Offset, count: 56)
            guard le32(record, 0) == 0x0606_4B50 else { throw ImageError.corrupt("bad zip64 record") }
            count = le64(record, 32)
            cdSize = le64(record, 40)
            cdOffset = le64(record, 48)
        }
        guard cdSize <= file.size, cdOffset <= file.size - cdSize else {
            throw ImageError.corrupt("bad zip central directory location")
        }
        let cd = try file.bytes(at: cdOffset, count: Int(cdSize))
        var entries: [Entry] = []
        var p = 0
        for _ in 0..<count {
            guard p + 46 <= cd.count, le32(cd, p) == 0x0201_4B50 else {
                throw ImageError.corrupt("bad zip central directory")
            }
            let nameLen = Int(le16(cd, p + 28)), extraLen = Int(le16(cd, p + 30))
            let commentLen = Int(le16(cd, p + 32))
            guard p + 46 + nameLen + extraLen <= cd.count else { throw ImageError.corrupt("truncated zip entry") }
            var entry = Entry(
                name: String(decoding: cd[(p + 46)..<(p + 46 + nameLen)], as: UTF8.self),
                method: le16(cd, p + 10), flags: le16(cd, p + 8), crc32: le32(cd, p + 16),
                compressedSize: UInt64(le32(cd, p + 20)), uncompressedSize: UInt64(le32(cd, p + 24)),
                localHeaderOffset: UInt64(le32(cd, p + 42)))
            applyZip64Extra(Array(cd[(p + 46 + nameLen)..<(p + 46 + nameLen + extraLen)]), to: &entry)
            entries.append(entry)
            p += 46 + nameLen + extraLen + commentLen
        }
        return entries
    }

    /// Zip64 extra field (id 1) holds 64-bit values for fields saturated at 0xFFFFFFFF, in order.
    private static func applyZip64Extra(_ extra: [UInt8], to e: inout Entry) {
        var p = 0
        while p + 4 <= extra.count {
            let id = le16(extra, p), size = Int(le16(extra, p + 2))
            if id == 1 {
                var q = p + 4
                let end = min(p + 4 + size, extra.count)
                if e.uncompressedSize == 0xFFFF_FFFF, q + 8 <= end { e.uncompressedSize = le64(extra, q); q += 8 }
                if e.compressedSize == 0xFFFF_FFFF, q + 8 <= end { e.compressedSize = le64(extra, q); q += 8 }
                if e.localHeaderOffset == 0xFFFF_FFFF, q + 8 <= end { e.localHeaderOffset = le64(extra, q) }
                return
            }
            p += 4 + size
        }
    }
}

/// Positional reads from a file.
final class RandomAccessFile {
    private let fd: Int32
    let size: UInt64

    init(path: String) throws {
        fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw ImageError.cannotOpen(path) }
        var st = stat()
        fstat(fd, &st)
        size = UInt64(st.st_size)
    }

    deinit { close(fd) }

    func bytes(at offset: UInt64, count: Int) throws -> [UInt8] {
        guard count >= 0, offset <= size, UInt64(count) <= size - offset else {
            throw ImageError.corrupt("zip structure points outside the file")
        }
        var out = [UInt8](repeating: 0, count: count)
        let n = out.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
        guard n == count else { throw ImageError.readFailed("short read") }
        return out
    }
}

func le16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }
func le32(_ b: [UInt8], _ o: Int) -> UInt32 { UInt32(le16(b, o)) | UInt32(le16(b, o + 2)) << 16 }
func le64(_ b: [UInt8], _ o: Int) -> UInt64 { UInt64(le32(b, o)) | UInt64(le32(b, o + 4)) << 32 }
