import Foundation

public enum WimError: Error, Equatable, CustomStringConvertible {
    case notAWim
    case unsupported(String)
    case corrupt(String)
    case io(String)

    public var description: String {
        switch self {
        case .notAWim: return "Not a Windows image (.wim) file."
        case .unsupported(let s): return "Unsupported Windows image: \(s)"
        case .corrupt(let s): return "The Windows image is damaged: \(s)"
        case .io(let s): return "Cannot read the Windows image: \(s)"
        }
    }
}

/// A resource header ("reshdr"): where a resource lives in the file and how big it is.
public struct WimResourceHeader: Equatable, Sendable {
    public static let byteCount = 24
    public static let flagMetadata: UInt8 = 0x02
    public static let flagCompressed: UInt8 = 0x04
    public static let flagSolid: UInt8 = 0x10
    public static let zero = WimResourceHeader(storedSize: 0, flags: 0, offset: 0, originalSize: 0)

    /// Bytes the resource occupies in the file (56 bits on disk).
    public var storedSize: UInt64
    public var flags: UInt8
    public var offset: UInt64
    public var originalSize: UInt64

    public init(storedSize: UInt64, flags: UInt8, offset: UInt64, originalSize: UInt64) {
        self.storedSize = storedSize
        self.flags = flags
        self.offset = offset
        self.originalSize = originalSize
    }

    init(_ bytes: [UInt8], at base: Int) {
        storedSize = bytes.le64(base) & 0x00FF_FFFF_FFFF_FFFF
        flags = bytes[base + 7]
        offset = bytes.le64(base + 8)
        originalSize = bytes.le64(base + 16)
    }

    func write(into bytes: inout [UInt8], at base: Int) {
        bytes.putLE64(storedSize & 0x00FF_FFFF_FFFF_FFFF, at: base)
        bytes[base + 7] = flags
        bytes.putLE64(offset, at: base + 8)
        bytes.putLE64(originalSize, at: base + 16)
    }
}

/// The 208-byte WIM header. Unknown fields are kept as they are when a header is rewritten.
public struct WimHeader: Equatable, Sendable {
    public static let byteCount = 208
    /// Set on every part of a split WIM.
    public static let flagSpanned: UInt32 = 0x08
    static let magic: [UInt8] = Array("MSWIM".utf8) + [0, 0, 0]

    public private(set) var bytes: [UInt8]

    public init(bytes: [UInt8]) throws {
        guard bytes.count >= Self.byteCount, Array(bytes[0..<8]) == Self.magic else { throw WimError.notAWim }
        guard bytes.le32(8) == UInt32(Self.byteCount) else { throw WimError.unsupported("unexpected header size") }
        self.bytes = Array(bytes[0..<Self.byteCount])
    }

    public var flags: UInt32 {
        get { bytes.le32(16) }
        set { bytes.putLE32(newValue, at: 16) }
    }

    public var guid: [UInt8] {
        get { Array(bytes[24..<40]) }
        set {
            precondition(newValue.count == 16, "a WIM GUID is 16 bytes")
            bytes.replaceSubrange(24..<40, with: newValue)
        }
    }

    public var partNumber: UInt16 {
        get { bytes.le16(40) }
        set { bytes.putLE16(newValue, at: 40) }
    }

    public var totalParts: UInt16 {
        get { bytes.le16(42) }
        set { bytes.putLE16(newValue, at: 42) }
    }

    public var imageCount: UInt32 { bytes.le32(44) }

    public var blobTable: WimResourceHeader {
        get { WimResourceHeader(bytes, at: 48) }
        set { newValue.write(into: &bytes, at: 48) }
    }

    public var xmlData: WimResourceHeader {
        get { WimResourceHeader(bytes, at: 72) }
        set { newValue.write(into: &bytes, at: 72) }
    }

    public var bootMetadata: WimResourceHeader {
        get { WimResourceHeader(bytes, at: 96) }
        set { newValue.write(into: &bytes, at: 96) }
    }

    public var bootIndex: UInt32 {
        get { bytes.le32(120) }
        set { bytes.putLE32(newValue, at: 120) }
    }

    public var integrity: WimResourceHeader {
        get { WimResourceHeader(bytes, at: 124) }
        set { newValue.write(into: &bytes, at: 124) }
    }
}

/// One 50-byte blob table entry.
public struct WimBlobEntry: Equatable, Sendable {
    public static let byteCount = 50

    public var resource: WimResourceHeader
    public var partNumber: UInt16
    public var referenceCount: UInt32
    /// SHA-1 of the uncompressed data.
    public var hash: [UInt8]

    public var isMetadata: Bool { resource.flags & WimResourceHeader.flagMetadata != 0 }

    init(_ bytes: [UInt8], at base: Int) {
        resource = WimResourceHeader(bytes, at: base)
        partNumber = bytes.le16(base + 24)
        referenceCount = bytes.le32(base + 26)
        hash = Array(bytes[(base + 30)..<(base + 50)])
    }

    func encoded() -> [UInt8] {
        var out = [UInt8](repeating: 0, count: Self.byteCount)
        resource.write(into: &out, at: 0)
        out.putLE16(partNumber, at: 24)
        out.putLE32(referenceCount, at: 26)
        out.replaceSubrange(30..<50, with: hash)
        return out
    }
}

/// One `<IMAGE>` of the WIM's XML description.
public struct WimImageInfo: Equatable, Sendable {
    public var index: Int
    public var name: String
    public var editionID: String?
    /// `<ARCH>`: 0 x86, 5 ARM, 9 x64, 12 ARM64.
    public var architecture: Int?
    public var majorVersion: Int?
    public var build: Int?
    public var defaultLanguage: String?
}

/// Reads the parts of a WIM that RufEtch needs: header, blob table and XML description.
public final class WimFile {
    /// Larger tables or XML than this mean a damaged or hostile file.
    static let maxTableBytes: UInt64 = 64 << 20
    static let maxXMLBytes: UInt64 = 4 << 20

    public let header: WimHeader
    public let fileSize: UInt64
    private let fd: Int32

    public init(path: String) throws {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw WimError.io("\(path): \(String(cString: strerror(errno)))") }
        var st = stat()
        let header: WimHeader
        do {
            guard fstat(fd, &st) == 0 else { throw WimError.io(String(cString: strerror(errno))) }
            header = try WimHeader(bytes: Self.read(fd, at: 0, count: WimHeader.byteCount, fileSize: UInt64(st.st_size)))
        } catch {
            close(fd)
            throw error
        }
        self.fd = fd
        self.fileSize = UInt64(st.st_size)
        self.header = header
    }

    deinit { close(fd) }

    public func read(at offset: UInt64, count: Int) throws -> [UInt8] {
        guard count >= 0 else { throw WimError.corrupt("negative length") }
        return try Self.read(fd, at: offset, count: count, fileSize: fileSize)
    }

    /// Fills `buffer` from `offset`; used to copy resources without decoding them.
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws {
        guard offset <= fileSize, UInt64(buffer.count) <= fileSize - offset else {
            throw WimError.corrupt("data beyond the end of the file")
        }
        var done = 0
        while done < buffer.count {
            let n = pread(fd, buffer.baseAddress! + done, buffer.count - done, off_t(offset) + off_t(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw WimError.io(String(cString: strerror(errno)))
            }
            if n == 0 { throw WimError.corrupt("unexpected end of file") }
            done += n
        }
    }

    public func blobTable() throws -> [WimBlobEntry] {
        let table = header.blobTable
        guard table.flags & WimResourceHeader.flagCompressed == 0 else { throw WimError.unsupported("compressed blob table") }
        guard table.storedSize % UInt64(WimBlobEntry.byteCount) == 0, table.storedSize <= Self.maxTableBytes else {
            throw WimError.corrupt("bad blob table size")
        }
        let bytes = try read(at: table.offset, count: Int(table.storedSize))
        return stride(from: 0, to: bytes.count, by: WimBlobEntry.byteCount).map { WimBlobEntry(bytes, at: $0) }
    }

    /// The XML description exactly as stored (UTF-16LE).
    public func xmlData() throws -> [UInt8] {
        let xml = header.xmlData
        guard xml.flags & WimResourceHeader.flagCompressed == 0 else { throw WimError.unsupported("compressed XML data") }
        guard xml.storedSize <= Self.maxXMLBytes else { throw WimError.corrupt("XML data too large") }
        return try read(at: xml.offset, count: Int(xml.storedSize))
    }

    public func images() throws -> [WimImageInfo] { try Self.parseImages(xml: xmlData()) }

    static func parseImages(xml bytes: [UInt8]) throws -> [WimImageInfo] {
        var body = ArraySlice(bytes)
        if body.starts(with: [0xFF, 0xFE]) { body = body.dropFirst(2) }
        guard body.count % 2 == 0 else { throw WimError.corrupt("odd-length XML") }
        let units = stride(from: body.startIndex, to: body.endIndex, by: 2).map {
            UInt16(body[$0]) | UInt16(body[$0 + 1]) << 8
        }
        let collector = ImageXMLCollector()
        let parser = XMLParser(data: Data(String(decoding: units, as: UTF16.self).utf8))
        parser.shouldResolveExternalEntities = false
        parser.delegate = collector
        guard parser.parse(), !collector.aborted else { throw WimError.corrupt("unreadable XML description") }
        return collector.images
    }

    private static func read(_ fd: Int32, at offset: UInt64, count: Int, fileSize: UInt64) throws -> [UInt8] {
        guard offset <= fileSize, UInt64(count) <= fileSize - offset else {
            throw WimError.corrupt("data beyond the end of the file")
        }
        var bytes = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let n = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + done, count - done, off_t(offset) + off_t(done)) }
            if n < 0 {
                if errno == EINTR { continue }
                throw WimError.io(String(cString: strerror(errno)))
            }
            if n == 0 { throw WimError.corrupt("unexpected end of file") }
            done += n
        }
        return bytes
    }
}

/// Streams the XML description so hostile input (entity bombs, deep nesting) is cut off early;
/// WIM XML never has a DTD.
private final class ImageXMLCollector: NSObject, XMLParserDelegate {
    static let maxDepth = 32
    static let maxElementText = 4096
    static let maxTotalText = 4 << 20

    var images: [WimImageInfo] = []
    var aborted = false
    private var stack: [String] = []
    private var current: WimImageInfo?
    private var displayName: String?
    private var text = ""
    private var elementBytes = 0
    private var totalText = 0

    private func abort(_ parser: XMLParser) {
        aborted = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { abort(parser) }

    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?,
                systemID: String?) { abort(parser) }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        stack.append(name)
        text = ""
        elementBytes = 0
        if stack.count > Self.maxDepth { return abort(parser) }
        if stack == ["WIM", "IMAGE"] {
            current = WimImageInfo(index: Int(attributes["INDEX"] ?? "") ?? 0, name: "")
            displayName = nil
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        // Bytes, not characters: a run of combining marks is a single Character.
        totalText += string.utf8.count
        elementBytes += string.utf8.count
        text += string
        if elementBytes > Self.maxElementText || totalText > Self.maxTotalText { abort(parser) }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        defer { stack.removeLast(); text = ""; elementBytes = 0 }
        guard current != nil, stack.count > 2 else {
            if stack == ["WIM", "IMAGE"], var image = current {
                if image.name.isEmpty { image.name = displayName ?? "" }
                images.append(image)
                current = nil
            }
            return
        }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch stack.dropFirst(2).joined(separator: "/") {
        case "NAME": current?.name = value
        case "DISPLAYNAME": displayName = value
        case "WINDOWS/EDITIONID": current?.editionID = value
        case "WINDOWS/ARCH": current?.architecture = Int(value)
        case "WINDOWS/VERSION/MAJOR": current?.majorVersion = Int(value)
        case "WINDOWS/VERSION/BUILD": current?.build = Int(value)
        case "WINDOWS/LANGUAGES/DEFAULT": current?.defaultLanguage = value
        default: break
        }
    }
}
