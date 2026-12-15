import Foundation

/// `wimlib-imagex` from Homebrew, used only as a test oracle; tests that need it are skipped without it.
public let wimlibPath = "/opt/homebrew/bin/wimlib-imagex"
public var hasWimlib: Bool { FileManager.default.isExecutableFile(atPath: wimlibPath) }

/// A minimal WIM: raw "blobs" (stored uncompressed), one metadata resource per image, a blob table
/// and the XML description. RufEtch's reader and splitter never decompress anything, so this is
/// enough to exercise them.
public struct SyntheticWim {
    public struct Image {
        public var name: String
        public var build: Int
        public var arch: Int
        public var language: String
        public var edition: String

        public init(name: String, build: Int, arch: Int, language: String, edition: String = "Professional") {
            self.edition = edition
            self.name = name
            self.build = build
            self.arch = arch
            self.language = language
        }
    }

    public var blobs: [Data]
    public var images: [Image]
    public var metadataSize = 1000
    public var bootIndex: UInt32 = 0

    public init(blobs: [Data], images: [Image]) {
        self.blobs = blobs
        self.images = images
    }

    /// Ten 50 KB blobs and two images.
    public static func sample(build: Int = 26100, arch: Int = 9) -> SyntheticWim {
        SyntheticWim(
            blobs: (0..<10).map { i in Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ i) }) },
            images: [Image(name: "Windows 11 Home", build: build, arch: arch, language: "en-US"),
                     Image(name: "Windows 11 Pro", build: build, arch: arch, language: "en-US")])
    }

    public func build() -> Data {
        var file = [UInt8](repeating: 0, count: 208)
        func entry(offset: Int, size: Int, flags: UInt8, seed: Int) -> [UInt8] {
            var e = [UInt8](repeating: 0, count: 50)
            e.put(UInt64(size), at: 0, width: 8)
            e[7] = flags
            e.put(UInt64(offset), at: 8, width: 8)
            e.put(UInt64(size), at: 16, width: 8)
            e.put(1, at: 24, width: 2)
            e.put(1, at: 26, width: 4)
            for i in 0..<20 { e[30 + i] = UInt8(truncatingIfNeeded: seed &* 31 &+ i) }
            return e
        }
        var blobEntries: [[UInt8]] = []
        for (i, blob) in blobs.enumerated() {
            blobEntries.append(entry(offset: file.count, size: blob.count, flags: 0, seed: i + 100))
            file += [UInt8](blob)
        }
        var metaEntries: [[UInt8]] = []
        for i in images.indices {
            metaEntries.append(entry(offset: file.count, size: metadataSize, flags: 0x02, seed: i))
            file += [UInt8](repeating: UInt8(i + 1), count: metadataSize)
        }
        let table = (metaEntries + blobEntries).flatMap { $0 }
        let tableOffset = file.count
        file += table
        let body = images.enumerated().map { i, image in
            "<IMAGE INDEX=\"\(i + 1)\"><WINDOWS><ARCH>\(image.arch)</ARCH><EDITIONID>\(image.edition)</EDITIONID>"
                + "<LANGUAGES><LANGUAGE>\(image.language)</LANGUAGE><DEFAULT>\(image.language)</DEFAULT></LANGUAGES>"
                + "<VERSION><MAJOR>10</MAJOR><MINOR>0</MINOR><BUILD>\(image.build)</BUILD></VERSION></WINDOWS>"
                + "<NAME>\(image.name)</NAME></IMAGE>"
        }.joined()
        let text = "<WIM><TOTALBYTES>\(file.count)</TOTALBYTES>\(body)</WIM>"
        let xml: [UInt8] = [0xFF, 0xFE] + text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let xmlOffset = file.count
        file += xml
        file.replaceSubrange(0..<8, with: Array("MSWIM".utf8) + [0, 0, 0])
        file.put(208, at: 8, width: 4)
        file.put(0x10D00, at: 12, width: 4)
        file.put(0x40082, at: 16, width: 4)
        file.put(32768, at: 20, width: 4)
        for i in 0..<16 { file[24 + i] = UInt8(i + 1) }
        file.put(1, at: 40, width: 2)
        file.put(1, at: 42, width: 2)
        file.put(UInt64(images.count), at: 44, width: 4)
        func reshdr(at base: Int, size: Int, offset: Int) {
            file.put(UInt64(size), at: base, width: 8)
            file[base + 7] = 0x02
            file.put(UInt64(offset), at: base + 8, width: 8)
            file.put(UInt64(size), at: base + 16, width: 8)
        }
        reshdr(at: 48, size: table.count, offset: tableOffset)
        reshdr(at: 72, size: xml.count, offset: xmlOffset)
        file.put(UInt64(bootIndex), at: 120, width: 4)
        return Data(file)
    }
}

fileprivate extension Array where Element == UInt8 {
    mutating func put(_ value: UInt64, at offset: Int, width: Int) {
        for i in 0..<width { self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(i))) }
    }
}
