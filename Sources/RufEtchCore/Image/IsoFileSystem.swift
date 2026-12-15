import Foundation

public enum IsoFileSystemError: Error, Equatable, CustomStringConvertible {
    case notIso9660
    case damaged(String)
    case tooLarge(String)

    public var description: String {
        switch self {
        case .notIso9660: return "The image has no ISO 9660 file system."
        case .damaged(let detail): return "The ISO's file system is damaged (\(detail))."
        case .tooLarge(let detail): return "The ISO's file system is too large to read (\(detail))."
        }
    }
}

/// The files of an ISO 9660 image (Rock Ridge, Joliet or plain names), read straight from the image
/// file. Nothing is mounted: macOS shows a hybrid ISO's partition map instead of its ISO 9660 file
/// system, and its cd9660 driver can hang in the kernel on Rock Ridge symbolic links.
/// The image is untrusted: every structure is bounds-checked and the walk is capped.
public final class IsoFileSystem: @unchecked Sendable {
    public struct Extent: Equatable, Sendable {
        /// Byte offset in the image file.
        public var offset: UInt64
        public var length: UInt64
    }

    public enum Naming: Equatable, Sendable { case rockRidge, joliet, plain }

    static let maxDirectoryBytes: UInt64 = 16 << 20
    static let maxEntries = 500_000
    static let maxDepth = 64
    static let maxLinkHops = 16
    static let maxContinuationBytes = 64 << 10
    /// Totals for the whole walk: the per-item caps alone would let many small records add up to an
    /// unbounded read.
    static let maxTotalDirectoryBytes: UInt64 = 256 << 20
    static let maxTotalContinuationBytes = 64 << 20

    public let imagePath: String
    public let volumeLabel: String
    public let naming: Naming
    /// Directories and regular files (file symbolic links appear as copies of their targets).
    public let tree: FileTree
    /// Symbolic links that are not copied: links to directories, dangling links, links leaving the image.
    public let skippedLinks: [String]
    private let extents: [String: [Extent]]

    public convenience init(path: String) throws {
        try self.init(path: path, totalDirectoryBytes: Self.maxTotalDirectoryBytes,
                      totalContinuationBytes: Self.maxTotalContinuationBytes)
    }

    init(path: String, totalDirectoryBytes: UInt64, totalContinuationBytes: Int) throws {
        let reader = try SectorReader(path: path)
        var walker = try DirectoryWalker(reader: reader, directoryBudget: totalDirectoryBytes,
                                         continuationBudget: totalContinuationBytes)
        try walker.walk()
        let resolved = walker.resolveLinks()
        imagePath = path
        volumeLabel = walker.label
        naming = walker.naming
        var files = walker.files
        for (path, target) in resolved.aliases { files[path] = files[target] }
        extents = files
        let fileList = files.map { FileTree.File(path: $0.key, size: $0.value.reduce(0) { $0 + $1.length }) }
        tree = FileTree(directories: walker.directories.sorted(), files: fileList.sorted { $0.path < $1.path })
        skippedLinks = resolved.skipped.sorted()
    }

    /// The file at `path` (as listed in `tree`), read from the image.
    public func open(_ path: String) throws -> ImageReader {
        guard let parts = extents[path] else { throw ImageError.readFailed("\(path): not in the ISO") }
        return try ExtentsReader(path: imagePath, extents: parts)
    }

    /// Case-insensitive lookup, for paths that differ in case between ISOs ("EFI/BOOT" vs "efi/boot").
    public func file(_ path: String) -> FileTree.File? {
        let wanted = path.lowercased()
        return tree.files.first { $0.path.lowercased() == wanted }
    }

    /// Contents of a small file (configuration files), at most `limit` bytes.
    public func contents(_ path: String, limit: Int = 1 << 20) throws -> Data {
        guard let file = tree.files.first(where: { $0.path == path }) else {
            throw ImageError.readFailed("\(path): not in the ISO")
        }
        guard file.size <= UInt64(limit) else { throw IsoFileSystemError.tooLarge(path) }
        let reader = try open(path)
        var data = Data(count: Int(file.size))
        var done = 0
        while done < data.count {
            let n = try data.withUnsafeMutableBytes {
                try reader.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[done...]))
            }
            if n == 0 { break }
            done += n
        }
        return data.prefix(done)
    }
}

/// Reads whole byte ranges of the image with `pread`.
private final class SectorReader {
    let fd: Int32
    let size: UInt64

    init(path: String) throws {
        fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw ImageError.cannotOpen("\(path): \(String(cString: strerror(errno)))") }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            close(fd)
            throw ImageError.cannotOpen(path)
        }
        size = UInt64(st.st_size)
    }

    deinit { close(fd) }

    func read(_ offset: UInt64, _ count: Int) throws -> [UInt8] {
        guard offset <= size, UInt64(count) <= size - offset else {
            throw IsoFileSystemError.damaged("a structure points past the end of the image")
        }
        var bytes = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let n = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + done, count - done, off_t(offset) + off_t(done)) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw ImageError.readFailed(n < 0 ? String(cString: strerror(errno)) : "unexpected end of the image") }
            done += n
        }
        return bytes
    }
}

/// One directory record, decoded.
private struct Record {
    var name: String
    var isDirectory: Bool
    var isMultiExtent: Bool
    var extent: IsoFileSystem.Extent
    var linkTarget: String?
    /// Rock Ridge "CL": the directory was relocated; its records live at this block.
    var childLink: UInt64?
    /// Rock Ridge "RE": this is the relocated copy; it is reached through its "CL" record instead.
    var isRelocated: Bool
}

private struct DirectoryWalker {
    let reader: SectorReader
    var blockSize: UInt64 = 2048
    var label = ""
    var naming = IsoFileSystem.Naming.plain
    var root: IsoFileSystem.Extent
    /// Bytes to skip at the start of every System Use area (SUSP "SP").
    var suspSkip = 0
    var files: [String: [IsoFileSystem.Extent]] = [:]
    var directories: [String] = []
    var links: [String: String] = [:]
    var entries = 0
    var visited: Set<UInt64> = []
    /// What is left of the whole walk's allowance.
    var directoryBudget: UInt64
    var continuationBudget: Int

    init(reader: SectorReader, directoryBudget: UInt64, continuationBudget: Int) throws {
        self.reader = reader
        self.directoryBudget = directoryBudget
        self.continuationBudget = continuationBudget
        var primary: [UInt8]?
        var joliet: [UInt8]?
        for sector in 16..<80 {
            guard UInt64(sector + 1) * 2048 <= reader.size else { break }
            let d = try reader.read(UInt64(sector) * 2048, 2048)
            guard Array(d[1..<6]) == Array("CD001".utf8) else { break }
            if d[0] == 255 { break }
            if d[0] == 1, primary == nil { primary = d }
            if d[0] == 2, joliet == nil, d[88] == 0x25, d[89] == 0x2F, [0x40, 0x43, 0x45].contains(d[90]) { joliet = d }
        }
        guard let pvd = primary else { throw IsoFileSystemError.notIso9660 }
        blockSize = UInt64(pvd.le16(128))
        guard [512, 1024, 2048].contains(blockSize) else { throw IsoFileSystemError.damaged("block size \(blockSize)") }
        label = String(decoding: pvd[40..<72], as: UTF8.self).trimmingCharacters(in: .whitespaces.union(.controlCharacters))
        root = Self.rootExtent(pvd, blockSize: blockSize)
        // Rock Ridge announces itself with SUSP "SP" in the root's "." record. Its names ("NM") are the
        // real ones; without them (hdiutil makehybrid writes only PX and TF), Joliet names are better.
        let first = try reader.read(root.offset, Int(min(root.length, 2048)))
        let skip = Self.suspSkip(firstRecord: first)
        if let skip, Self.hasNames(first, skip: skip) {
            naming = .rockRidge
            suspSkip = skip
        } else if let svd = joliet {
            naming = .joliet
            root = Self.rootExtent(svd, blockSize: blockSize)
        } else if let skip {
            naming = .rockRidge
            suspSkip = skip
        }
    }

    /// True when a record in this directory block carries a Rock Ridge "NM" entry.
    static func hasNames(_ block: [UInt8], skip: Int) -> Bool {
        var offset = 0
        while offset + 34 <= block.count, block[offset] >= 34, offset + Int(block[offset]) <= block.count {
            let r = block[offset..<(offset + Int(block[offset]))]
            offset += Int(block[offset])
            let nameLength = Int(r[r.startIndex + 32])
            var i = r.startIndex + 33 + nameLength + (nameLength % 2 == 0 ? 1 : 0) + skip
            while i + 4 <= r.endIndex, r[i + 2] >= 4 {
                if r[i] == 0x4E, r[i + 1] == 0x4D { return true }   // "NM"
                i += Int(r[i + 2])
            }
        }
        return false
    }

    static func rootExtent(_ descriptor: [UInt8], blockSize: UInt64) -> IsoFileSystem.Extent {
        IsoFileSystem.Extent(offset: UInt64(descriptor.le32(156 + 2)) * blockSize, length: UInt64(descriptor.le32(156 + 10)))
    }

    static func suspSkip(firstRecord d: [UInt8]) -> Int? {
        guard d.count >= 34, d[0] >= 34, Int(d[0]) <= d.count else { return nil }
        let nameLength = Int(d[32])
        let sua = 33 + nameLength + (nameLength % 2 == 0 ? 1 : 0)
        guard sua + 7 <= Int(d[0]), d[sua] == 0x53, d[sua + 1] == 0x50, d[sua + 4] == 0xBE, d[sua + 5] == 0xEF else { return nil }
        return Int(d[sua + 6])
    }

    mutating func walk() throws {
        try walk(root, path: "", depth: 0)
    }

    private mutating func walk(_ dir: IsoFileSystem.Extent, path: String, depth: Int) throws {
        guard depth <= IsoFileSystem.maxDepth else { throw IsoFileSystemError.tooLarge("directories nested too deeply") }
        guard dir.length <= IsoFileSystem.maxDirectoryBytes else { throw IsoFileSystemError.tooLarge("directory \(path)") }
        guard visited.insert(dir.offset).inserted else { throw IsoFileSystemError.damaged("directory loop at \(path)") }
        guard dir.length <= directoryBudget else { throw IsoFileSystemError.tooLarge("directories") }
        directoryBudget -= dir.length
        let data = try reader.read(dir.offset, Int(dir.length))
        var pending: (name: String, extents: [IsoFileSystem.Extent])?
        for record in try records(in: data) {
            entries += 1
            guard entries <= IsoFileSystem.maxEntries else { throw IsoFileSystemError.tooLarge("too many files") }
            if record.isRelocated { continue }
            // C path functions stop at NUL, so "..\0x" would become "..".
            guard !record.name.contains("\0") else { throw IsoFileSystemError.damaged("file name with a NUL byte") }
            guard !record.name.isEmpty, record.name != ".", record.name != "..", !record.name.contains("/") else { continue }
            let full = path.isEmpty ? record.name : path + "/" + record.name
            if let target = record.linkTarget {
                links[full] = target
            } else if record.isDirectory || record.childLink != nil {
                if naming == .rockRidge && path.isEmpty && record.name == "rr_moved" { continue }
                var child = record.extent
                if let block = record.childLink {
                    let first = try reader.read(block * blockSize, Int(min(blockSize, 2048)))
                    guard first.count >= 34 else { throw IsoFileSystemError.damaged("relocated directory") }
                    child = IsoFileSystem.Extent(offset: block * blockSize, length: UInt64(first.le32(10)))
                }
                directories.append(full)
                try walk(child, path: full, depth: depth + 1)
            } else {
                // A file over 4 GiB is several records with the same name; all but the last are flagged.
                var parts = [record.extent]
                if let p = pending {
                    guard p.name == record.name else { throw IsoFileSystemError.damaged("split file \(p.name)") }
                    parts = p.extents + parts
                }
                if record.isMultiExtent {
                    pending = (record.name, parts)
                    continue
                }
                pending = nil
                files[full] = parts.filter { $0.length > 0 }
            }
        }
        if let p = pending { throw IsoFileSystemError.damaged("split file \(p.name)") }
    }

    private mutating func records(in data: [UInt8]) throws -> [Record] {
        var result: [Record] = []
        var offset = 0
        let block = Int(blockSize)
        while offset < data.count {
            let length = Int(data[offset])
            if length == 0 {   // records never cross a block boundary: the rest of this block is padding
                offset = (offset / block + 1) * block
                continue
            }
            guard length >= 34, offset + length <= data.count else { throw IsoFileSystemError.damaged("directory record") }
            let r = Array(data[offset..<(offset + length)])
            offset += length
            let nameLength = Int(r[32])
            guard 33 + nameLength <= length else { throw IsoFileSystemError.damaged("directory record name") }
            guard r[26] == 0, r[27] == 0 else { throw IsoFileSystemError.damaged("interleaved files are not supported") }
            let flags = r[25]
            if flags & 0x04 != 0 { continue }   // associated (resource fork) file
            let raw = Array(r[33..<(33 + nameLength)])
            var record = Record(name: "", isDirectory: flags & 0x02 != 0, isMultiExtent: flags & 0x80 != 0,
                                extent: IsoFileSystem.Extent(offset: UInt64(r.le32(2)) * blockSize, length: UInt64(r.le32(10))),
                                linkTarget: nil, childLink: nil, isRelocated: false)
            if raw == [0] || raw == [1] {
                record.name = raw == [0] ? "." : ".."
                result.append(record)
                continue
            }
            switch naming {
            case .rockRidge:
                let sua = 33 + nameLength + (nameLength % 2 == 0 ? 1 : 0) + suspSkip
                let rr = try rockRidge(sua < length ? Array(r[sua...]) : [])
                record.name = rr.name ?? Self.plainName(raw, lowercase: false)
                record.linkTarget = rr.link
                record.childLink = rr.childLink
                record.isRelocated = rr.relocated
                if let mode = rr.mode, mode & 0o170000 == 0o120000, record.linkTarget == nil { record.linkTarget = "" }
            case .joliet:
                record.name = Self.jolietName(raw)
            case .plain:
                record.name = Self.plainName(raw, lowercase: true)
            }
            result.append(record)
        }
        return result
    }

    /// "README.TXT;1" → "README.TXT" (or lower case for plain ISO 9660, as libcdio and Rufus do).
    static func plainName(_ raw: [UInt8], lowercase: Bool) -> String {
        var name = String(decoding: raw, as: UTF8.self)
        if let semicolon = name.lastIndex(of: ";") { name = String(name[..<semicolon]) }
        if name.hasSuffix(".") { name.removeLast() }
        return lowercase ? name.lowercased() : name
    }

    static func jolietName(_ raw: [UInt8]) -> String {
        var units: [UInt16] = []
        var i = 0
        while i + 1 < raw.count {
            units.append(UInt16(raw[i]) << 8 | UInt16(raw[i + 1]))
            i += 2
        }
        var name = String(decoding: units, as: UTF16.self)
        if let semicolon = name.lastIndex(of: ";") { name = String(name[..<semicolon]) }
        return name
    }

    private struct RockRidge {
        var name: String?
        var link: String?
        var mode: UInt32?
        var childLink: UInt64?
        var relocated = false
    }

    /// Decodes the SUSP entries of one record, following "CE" continuation areas.
    private mutating func rockRidge(_ area: [UInt8]) throws -> RockRidge {
        var result = RockRidge()
        var name: [UInt8] = []
        var hasName = false
        var components: [String] = []
        var current: [UInt8] = []
        var continuing = false
        var hasLink = false
        var queue = [area]
        var continuations = 0
        while !queue.isEmpty {
            let sua = queue.removeFirst()
            var i = 0
            while i + 4 <= sua.count {
                let signature = String(decoding: sua[i..<(i + 2)], as: UTF8.self)
                let length = Int(sua[i + 2])
                guard length >= 4, i + length <= sua.count else { break }
                let body = Array(sua[(i + 4)..<(i + length)])
                i += length
                switch signature {
                case "NM" where !body.isEmpty:
                    if body[0] & 0x06 == 0 {   // not "." or ".."
                        name += body[1...]
                        hasName = true
                    }
                case "SL" where !body.isEmpty:
                    hasLink = true
                    var j = 1
                    while j + 2 <= body.count {
                        let flags = body[j], count = Int(body[j + 1])
                        guard j + 2 + count <= body.count else { break }
                        let text = Array(body[(j + 2)..<(j + 2 + count)])
                        j += 2 + count
                        if flags & 0x02 != 0 { components.append("."); continue }
                        if flags & 0x04 != 0 { components.append(".."); continue }
                        if flags & 0x08 != 0 { components = [""]; continue }   // absolute: starts at the root
                        current += text
                        continuing = flags & 0x01 != 0
                        if !continuing {
                            components.append(String(decoding: current, as: UTF8.self))
                            current = []
                        }
                    }
                case "PX" where body.count >= 4:
                    result.mode = body.le32(0)
                case "CL" where body.count >= 4:
                    result.childLink = UInt64(body.le32(0))
                case "RE":
                    result.relocated = true
                case "CE" where body.count >= 24:
                    continuations += 1
                    let length = Int(body.le32(16))
                    guard continuations <= 16, length <= IsoFileSystem.maxContinuationBytes else {
                        throw IsoFileSystemError.damaged("Rock Ridge continuation")
                    }
                    guard length <= continuationBudget else { throw IsoFileSystemError.tooLarge("Rock Ridge continuation areas") }
                    continuationBudget -= length
                    queue.append(try reader.read(UInt64(body.le32(0)) * blockSize + UInt64(body.le32(8)), length))
                case "ST":
                    i = sua.count
                default:
                    continue
                }
            }
        }
        if hasName { result.name = String(decoding: name, as: UTF8.self) }
        if hasLink {
            if !current.isEmpty { components.append(String(decoding: current, as: UTF8.self)) }
            result.link = components.joined(separator: "/")
        }
        return result
    }

    /// Links to regular files become copies; everything else is skipped (FAT32 has no links).
    func resolveLinks() -> (aliases: [String: String], skipped: [String]) {
        var aliases: [String: String] = [:]
        var skipped: [String] = []
        for (path, _) in links {
            if let target = resolve(path) { aliases[path] = target } else { skipped.append(path) }
        }
        return (aliases, skipped)
    }

    private func resolve(_ link: String) -> String? {
        var path = link
        for _ in 0..<IsoFileSystem.maxLinkHops {
            guard let target = links[path], !target.isEmpty else { return files[path] != nil ? path : nil }
            var parts: [String] = target.hasPrefix("/") ? [] : path.split(separator: "/").dropLast().map(String.init)
            for component in target.split(separator: "/", omittingEmptySubsequences: true) {
                switch component {
                case ".": continue
                case "..":
                    guard !parts.isEmpty else { return nil }   // leaves the image
                    parts.removeLast()
                default: parts.append(String(component))
                }
            }
            path = parts.joined(separator: "/")
            if files[path] != nil { return path }
            if links[path] == nil { return nil }   // a directory or nothing
        }
        return nil
    }
}

/// Reads a file stored as one or more extents of the image.
final class ExtentsReader: ImageReader {
    private var readers: [FileImageReader]
    private let total: UInt64
    private var consumed: UInt64 = 0

    var uncompressedSize: UInt64? { total }
    var sourceSize: UInt64 { total }
    var sourceConsumed: UInt64 { consumed }

    init(path: String, extents: [IsoFileSystem.Extent]) throws {
        readers = try extents.map { try FileImageReader(path: path, offset: $0.offset, length: $0.length, noCache: true) }
        total = extents.reduce(0) { $0 + $1.length }
        // FileImageReader clamps at the end of the file; a truncated image must not pass as a shorter file.
        guard readers.reduce(0, { $0 + ($1.uncompressedSize ?? 0) }) == total else {
            throw IsoFileSystemError.damaged("a file extends past the end of the image")
        }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        while let first = readers.first {
            let n = try first.read(into: buffer)
            if n > 0 {
                consumed += UInt64(n)
                return n
            }
            readers.removeFirst()
        }
        return 0
    }
}
