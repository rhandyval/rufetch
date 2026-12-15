import Foundation
@testable import RufEtchCore

struct Ext4PeekError: Error, CustomStringConvertible {
    let description: String
}

/// Reads what mke2fs made, since macOS cannot mount ext4: the superblock, and small files in the root
/// directory of a fresh file system (extent trees of depth 0). Use an image file or the buffered
/// /dev/diskNsM node; the raw node only takes sector-aligned reads.
struct Ext4Peek {
    let label: String
    let blockSize: UInt64
    let compatFeatures: UInt32
    let incompatFeatures: UInt32
    private let handle: FileHandle
    private let inodesPerGroup: UInt64
    private let inodeSize: UInt64
    private let descriptorSize: UInt64

    init(path: String) throws {
        handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        let sb = try Self.read(handle, at: 1024, count: 1024)
        guard sb.le16(0x38) == 0xEF53 else { throw Ext4PeekError(description: "\(path): no ext4 superblock") }
        blockSize = 1024 << UInt64(sb.le32(0x18))
        inodesPerGroup = UInt64(sb.le32(0x28))
        inodeSize = UInt64(sb.le16(0x58))
        compatFeatures = sb.le32(0x5C)
        incompatFeatures = sb.le32(0x60)
        descriptorSize = incompatFeatures & 0x80 != 0 ? UInt64(sb.le16(0xFE)) : 32
        label = String(decoding: sb[0x78..<0x88].prefix { $0 != 0 }, as: UTF8.self)
    }

    /// Contents of a file in the root directory; nil when there is none.
    func file(_ name: String) throws -> Data? {
        let root = try contents(ofInode: 2)
        var offset = 0
        while offset + 8 <= root.count {
            let entry = [UInt8](root[offset..<(offset + 8)])
            let inode = entry.le32(0), length = Int(entry.le16(4)), nameLength = Int(entry[6])
            guard length >= 8 else { break }
            if inode != 0, offset + 8 + nameLength <= root.count,
               String(decoding: root[(offset + 8)..<(offset + 8 + nameLength)], as: UTF8.self) == name {
                return try contents(ofInode: UInt64(inode))
            }
            offset += length
        }
        return nil
    }

    private func contents(ofInode number: UInt64) throws -> Data {
        let group = (number - 1) / inodesPerGroup, index = (number - 1) % inodesPerGroup
        let descriptors = blockSize > 1024 ? blockSize : 2 * blockSize
        let descriptor = try Self.read(handle, at: descriptors + group * descriptorSize, count: Int(descriptorSize))
        var table = UInt64(descriptor.le32(8))
        if descriptorSize >= 64 { table |= UInt64(descriptor.le32(0x28)) << 32 }
        let inode = try Self.read(handle, at: table * blockSize + index * inodeSize, count: Int(inodeSize))
        let size = UInt64(inode.le32(4)) | UInt64(inode.le32(0x6C)) << 32
        let tree = Array(inode[0x28..<(0x28 + 60)])
        guard tree.le16(0) == 0xF30A, tree.le16(6) == 0 else {
            throw Ext4PeekError(description: "inode \(number): not a small extent tree")
        }
        var data = Data()
        for i in 0..<Int(tree.le16(2)) {
            let e = 12 + 12 * i
            let blocks = UInt64(tree.le16(e + 4) & 0x7FFF)
            let start = UInt64(tree.le16(e + 6)) << 32 | UInt64(tree.le32(e + 8))
            data.append(contentsOf: try Self.read(handle, at: start * blockSize, count: Int(blocks * blockSize)))
        }
        return data.prefix(Int(size))
    }

    private static func read(_ handle: FileHandle, at offset: UInt64, count: Int) throws -> [UInt8] {
        try handle.seek(toOffset: offset)
        let data = try handle.read(upToCount: count) ?? Data()
        guard data.count == count else { throw Ext4PeekError(description: "short read at \(offset)") }
        return [UInt8](data)
    }
}
