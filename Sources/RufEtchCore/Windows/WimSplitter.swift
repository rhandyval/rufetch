import Foundation

public struct WimSplitProgress: Equatable, Sendable {
    public var bytesDone: UInt64
    public var bytesTotal: UInt64
    public var part: Int
    public var partCount: Int
}

/// Splits a WIM into `.swm` parts laid out like `wimlib-imagex split`: resources are copied byte for
/// byte and each part gets its own blob table. The output is identical to wimlib's when every resource
/// is compressed; wimlib also compresses resources stored uncompressed (Microsoft's install.wim has a
/// few thousand small ones), which this does not, so those parts come out slightly larger. Windows
/// Setup installs from `install.swm`, `install2.swm`, … when `install.wim` is over FAT32's 4 GiB limit.
public enum WimSplitter {
    /// 3800 MiB, as Rufus uses: every part stays under 4 GiB with room for its tables.
    public static let defaultPartSize: UInt64 = 3800 << 20
    static let copyChunk = 4 << 20

    /// "install.swm", "install2.swm", "install3.swm", …
    public static func partName(base: String, part: Int) -> String {
        guard part > 1 else { return base }
        let ext = (base as NSString).pathExtension
        let stem = (base as NSString).deletingPathExtension
        return ext.isEmpty ? "\(stem)\(part)" : "\(stem)\(part).\(ext)"
    }

    /// wimlib's assignment: metadata resources open part 1, then blobs in file order; a blob that
    /// would bring a non-empty part to `maxPartSize` or more starts the next part.
    static func plan(_ entries: [WimBlobEntry], maxPartSize: UInt64) -> [[WimBlobEntry]] {
        let metadata = entries.filter(\.isMetadata)
        var parts: [[WimBlobEntry]] = [metadata]
        var size = metadata.reduce(UInt64(0)) { $0 + $1.resource.storedSize }
        let blobs = entries.filter { !$0.isMetadata }.enumerated()
            .sorted { ($0.element.resource.offset, $0.offset) < ($1.element.resource.offset, $1.offset) }
            .map(\.element)
        for blob in blobs {
            if size != 0 && size + blob.resource.storedSize >= maxPartSize {
                parts.append([])
                size = 0
            }
            parts[parts.count - 1].append(blob)
            size += blob.resource.storedSize
        }
        return parts
    }

    /// Writes the parts into `directory` and returns them with their hashes. `reportedDirectory`
    /// only prefixes the paths in the result (e.g. "sources").
    @discardableResult
    public static func split(source: String, into directory: URL, baseName: String = "install.swm",
                             reportedDirectory: String = "", maxPartSize: UInt64 = defaultPartSize,
                             guid: [UInt8]? = nil, isCancelled: () -> Bool = { false },
                             onProgress: (WimSplitProgress) -> Void = { _ in }) throws -> [WrittenFile] {
        let wim = try WimFile(path: source)
        let header = wim.header
        guard header.totalParts == 1 else { throw WimError.unsupported("the image is already split") }
        if let guid, guid.count != 16 { throw WimError.unsupported("a WIM GUID is 16 bytes") }
        // wimlib ignores entries with an all-zero hash, unreferenced metadata, empty blobs and repeated blob
        // hashes, and refuses shared metadata.
        var seenHashes = Set<[UInt8]>()
        let entries = try wim.blobTable().filter { e in
            guard e.hash.contains(where: { $0 != 0 }) else { return false }
            if e.isMetadata {
                if e.referenceCount > 1 { throw WimError.corrupt("a metadata resource is shared") }
                return e.referenceCount != 0
            }
            return e.resource.originalSize != 0 && seenHashes.insert(e.hash).inserted
        }
        guard entries.filter(\.isMetadata).count == Int(header.imageCount) else {
            throw WimError.corrupt("the image list does not match the blob table")
        }
        if entries.contains(where: { $0.resource.flags & WimResourceHeader.flagSolid != 0 }) {
            throw WimError.unsupported("solid-compressed images (.esd) cannot be split")
        }
        for e in entries where e.resource.offset > wim.fileSize || e.resource.storedSize > wim.fileSize - e.resource.offset {
            throw WimError.corrupt("a resource lies beyond the end of the file")
        }
        var total: UInt64 = 0
        for e in entries {
            let (sum, overflow) = total.addingReportingOverflow(e.resource.storedSize)
            if overflow { throw WimError.corrupt("the blob table describes more data than the file holds") }
            total = sum
        }
        guard total <= wim.fileSize else { throw WimError.corrupt("the blob table describes more data than the file holds") }
        let xml = try wim.xmlData()
        let parts = plan(entries, maxPartSize: maxPartSize)
        guard parts.count <= Int(UInt16.max) else { throw WimError.corrupt("too many parts") }
        let setGUID = guid ?? (0..<16).map { _ in UInt8.random(in: 0...255) }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: copyChunk, alignment: 4096)
        defer { buffer.deallocate() }

        var done: UInt64 = 0
        var written: [WrittenFile] = []
        for (index, partEntries) in parts.enumerated() {
            let number = index + 1
            let name = partName(base: baseName, part: number)
            // In the file: blobs in order, then (part 1 only) the metadata resources.
            let ordered = partEntries.filter { !$0.isMetadata } + partEntries.filter(\.isMetadata)
            var offset = UInt64(WimHeader.byteCount)
            var moved: [WimBlobEntry] = []
            for e in ordered {
                var m = e
                m.resource.offset = offset
                m.partNumber = UInt16(number)
                moved.append(m)
                offset += e.resource.storedSize
            }
            let metadata = moved.filter(\.isMetadata)
            // The table lists metadata first, as wimlib writes it.
            let table = (metadata + moved.filter { !$0.isMetadata }).flatMap { $0.encoded() }

            var partHeader = header
            partHeader.flags |= WimHeader.flagSpanned
            partHeader.guid = setGUID
            partHeader.partNumber = UInt16(number)
            partHeader.totalParts = UInt16(parts.count)
            partHeader.blobTable = WimResourceHeader(storedSize: UInt64(table.count), flags: header.blobTable.flags,
                                                     offset: offset, originalSize: UInt64(table.count))
            partHeader.xmlData = WimResourceHeader(storedSize: UInt64(xml.count), flags: header.xmlData.flags,
                                                   offset: offset + UInt64(table.count),
                                                   originalSize: header.xmlData.originalSize)
            partHeader.integrity = .zero
            // wimlib clears the boot image in every part.
            partHeader.bootIndex = 0
            partHeader.bootMetadata = .zero

            let writer = try HashingFileWriter(path: directory.appendingPathComponent(name).path)
            try partHeader.bytes.withUnsafeBytes { try writer.write($0) }
            for e in ordered {
                var from = e.resource.offset
                var remaining = e.resource.storedSize
                while remaining > 0 {
                    if isCancelled() { throw FlashError.cancelled }
                    let n = Int(min(UInt64(copyChunk), remaining))
                    let slice = UnsafeMutableRawBufferPointer(rebasing: buffer[0..<n])
                    try wim.read(into: slice, at: from)
                    try writer.write(UnsafeRawBufferPointer(slice))
                    from += UInt64(n)
                    remaining -= UInt64(n)
                    done += UInt64(n)
                    onProgress(WimSplitProgress(bytesDone: done, bytesTotal: total, part: number, partCount: parts.count))
                }
            }
            try table.withUnsafeBytes { try writer.write($0) }
            try xml.withUnsafeBytes { try writer.write($0) }
            let result = try writer.finish()
            let path = reportedDirectory.isEmpty ? name : reportedDirectory + "/" + name
            written.append(WrittenFile(path: path, size: result.size, sha256: result.sha256))
        }
        return written
    }
}
