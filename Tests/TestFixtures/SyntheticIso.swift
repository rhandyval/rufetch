import Foundation

/// A small ISO 9660 image with Rock Ridge names, symbolic links (optionally in a SUSP continuation
/// area, as Debian's are) and split files, for tests of the ISO reader. Directories must fit one block.
public struct SyntheticIso {
    public enum Node {
        case file(Data)
        case directory
        case symlink(String, inContinuationArea: Bool = false)
        /// A file stored as several extents (how files over 4 GiB are written), each part one extent.
        case split([Data])
    }

    public var label: String
    public var entries: [(path: String, node: Node)]
    public var rockRidge = true
    /// Puts an MBR with one partition in the system area, like an isohybrid image.
    public var hybridMBR = false

    public init(label: String, entries: [(path: String, node: Node)]) {
        self.label = label
        self.entries = entries
    }

    static let block = 2048

    public func build() -> Data {
        // Parents first; every directory gets one block, then the continuation area, then file data.
        var dirs = [""]
        for (path, node) in entries {
            var parent = (path as NSString).deletingLastPathComponent
            var missing: [String] = []
            while !parent.isEmpty, !dirs.contains(parent) { missing.insert(parent, at: 0); parent = (parent as NSString).deletingLastPathComponent }
            dirs += missing
            if case .directory = node, !dirs.contains(path) { dirs.append(path) }
        }
        let nodes = entries + dirs.dropFirst().filter { d in !entries.contains { $0.path == d } }.map { (path: $0, node: Node.directory) }
        let firstDir = 18
        let dirLBA = Dictionary(uniqueKeysWithValues: dirs.enumerated().map { ($1, firstDir + $0) })
        let ceLBA = firstDir + dirs.count
        var next = ceLBA + 1
        var dataLBA: [String: [Int]] = [:]
        var payload: [(Int, Data)] = []
        for (path, node) in entries {
            let parts: [Data]
            switch node {
            case .file(let data): parts = [data]
            case .split(let pieces): parts = pieces
            default: continue
            }
            var lbas: [Int] = []
            for part in parts {
                lbas.append(next)
                payload.append((next, part))
                next += max(1, (part.count + Self.block - 1) / Self.block)
            }
            dataLBA[path] = lbas
        }
        var image = [UInt8](repeating: 0, count: next * Self.block)
        var ce: [UInt8] = []

        func put(_ bytes: [UInt8], at offset: Int) { image.replaceSubrange(offset..<(offset + bytes.count), with: bytes) }
        func both32(_ v: Int) -> [UInt8] {
            let u = UInt32(v)
            return [UInt8(u & 0xFF), UInt8(u >> 8 & 0xFF), UInt8(u >> 16 & 0xFF), UInt8(u >> 24),
                    UInt8(u >> 24), UInt8(u >> 16 & 0xFF), UInt8(u >> 8 & 0xFF), UInt8(u & 0xFF)]
        }
        func entry(_ sig: String, _ body: [UInt8]) -> [UInt8] { Array(sig.utf8) + [UInt8(4 + body.count), 1] + body }
        func px(_ mode: Int) -> [UInt8] { entry("PX", both32(mode) + both32(1) + both32(0) + both32(0)) }
        func record(_ id: [UInt8], lba: Int, size: Int, flags: UInt8, sua: [UInt8]) -> [UInt8] {
            var r = [UInt8](repeating: 0, count: 33)
            r.replaceSubrange(2..<10, with: both32(lba))
            r.replaceSubrange(10..<18, with: both32(size))
            r[25] = flags
            r[28] = 1; r[31] = 1   // volume sequence number 1 (both-endian)
            r[32] = UInt8(id.count)
            r += id
            if id.count % 2 == 0 { r.append(0) }
            r += sua
            if r.count % 2 == 1 { r.append(0) }
            r[0] = UInt8(r.count)
            return r
        }
        func isoName(_ name: String, file: Bool) -> [UInt8] {
            let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_" + (file ? "." : ""))
            let base = String(name.uppercased().map { allowed.contains($0) ? $0 : "_" }.prefix(30))
            return Array((file ? base + ";1" : base).utf8)
        }
        func slBody(_ target: String) -> [UInt8] {
            var body: [UInt8] = [0]
            if target.hasPrefix("/") { body += [0x08, 0] }
            for part in target.split(separator: "/") {
                switch part {
                case ".": body += [0x02, 0]
                case "..": body += [0x04, 0]
                default: body += [0, UInt8(part.utf8.count)] + Array(part.utf8)
                }
            }
            return body
        }

        for dir in dirs {
            let lba = dirLBA[dir]!
            let parent = dirLBA[(dir as NSString).deletingLastPathComponent] ?? lba
            var block: [UInt8] = []
            let dotSUA = rockRidge && dir.isEmpty ? Array("SP".utf8) + [7, 1, 0xBE, 0xEF, 0] : []
            block += record([0], lba: lba, size: Self.block, flags: 2, sua: dotSUA)
            block += record([1], lba: parent, size: Self.block, flags: 2, sua: [])
            let children = nodes.filter { ($0.path as NSString).deletingLastPathComponent == dir }
                .sorted { $0.path < $1.path }
            for (path, node) in children {
                let name = (path as NSString).lastPathComponent
                let nm = rockRidge ? entry("NM", [0] + Array(name.utf8)) : []
                switch node {
                case .directory:
                    block += record(isoName(name, file: false), lba: dirLBA[path]!, size: Self.block, flags: 2,
                                    sua: rockRidge ? nm + px(0o40755) : [])
                case .file(let data):
                    block += record(isoName(name, file: true), lba: dataLBA[path]![0], size: data.count, flags: 0,
                                    sua: rockRidge ? nm + px(0o100644) : [])
                case .split(let pieces):
                    for (i, piece) in pieces.enumerated() {
                        block += record(isoName(name, file: true), lba: dataLBA[path]![i], size: piece.count,
                                        flags: i < pieces.count - 1 ? 0x80 : 0, sua: rockRidge ? nm + px(0o100644) : [])
                    }
                case .symlink(let target, let inContinuation):
                    guard rockRidge else { continue }
                    let sl = entry("SL", slBody(target))
                    var sua = nm + px(0o120777)
                    if inContinuation {
                        sua += entry("CE", both32(ceLBA) + both32(ce.count) + both32(sl.count))
                        ce += sl
                    } else {
                        sua += sl
                    }
                    block += record(isoName(name, file: true), lba: 0, size: 0, flags: 0, sua: sua)
                }
            }
            precondition(block.count <= Self.block, "SyntheticIso: directory \(dir) needs more than one block")
            put(block, at: lba * Self.block)
        }
        precondition(ce.count <= Self.block)
        put(ce, at: ceLBA * Self.block)
        for (lba, data) in payload { put(Array(data), at: lba * Self.block) }

        var pvd = [UInt8](repeating: 0, count: Self.block)
        pvd[0] = 1
        pvd.replaceSubrange(1..<6, with: Array("CD001".utf8))
        pvd[6] = 1
        let id = Array(label.utf8.prefix(32)) + [UInt8](repeating: 0x20, count: 32 - min(32, label.utf8.count))
        pvd.replaceSubrange(40..<72, with: id)
        pvd.replaceSubrange(80..<88, with: both32(next))
        pvd.replaceSubrange(128..<132, with: [0x00, 0x08, 0x08, 0x00])   // block size 2048, both-endian
        pvd.replaceSubrange(156..<190, with: record([0], lba: firstDir, size: Self.block, flags: 2, sua: []))
        put(pvd, at: 16 * Self.block)
        var terminator = [UInt8](repeating: 0, count: Self.block)
        terminator[0] = 255
        terminator.replaceSubrange(1..<6, with: Array("CD001".utf8))
        terminator[6] = 1
        put(terminator, at: 17 * Self.block)
        if hybridMBR {
            image[446 + 4] = 0x17
            image.replaceSubrange((446 + 8)..<(446 + 12), with: [0, 0, 0, 0])
            image.replaceSubrange((446 + 12)..<(446 + 16), with: [UInt8(next * 4 & 0xFF), UInt8(next * 4 >> 8 & 0xFF), UInt8(next * 4 >> 16 & 0xFF), 0])
            image[510] = 0x55
            image[511] = 0xAA
        }
        return Data(image)
    }
}
