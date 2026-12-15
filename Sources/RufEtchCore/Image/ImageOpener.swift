import Foundation

/// Opens any supported image file as a stream of the bytes to write.
public enum ImageOpener {
    private static func detect(_ file: FileImageReader) throws -> ImageFormat {
        let format = ImageFormat.detect(header: try file.peek(ImageFormat.headerLength),
                                        trailer: try file.peekTrailer(ImageFormat.trailerLength))
        if let name = format.unsupportedName { throw ImageError.unsupported("\(name) images are not supported yet") }
        return format
    }

    public static func format(ofFileAt path: String) throws -> ImageFormat {
        try detect(FileImageReader(path: path))
    }

    public static func open(path: String) throws -> ImageReader {
        let file = try FileImageReader(path: path)
        switch try detect(file) {
        case .raw: return file
        case .gzip: return DecodingReader(source: file, codec: try ZlibCodec(windowBits: 15 + 32))
        case .bzip2: return DecodingReader(source: file, codec: try Bzip2Codec())
        case .xz: return DecodingReader(source: file, codec: try LzmaCodec())
        case .zip: return try ZipArchive(path: path).openImage()
        case .zstd, .sevenZip, .rar, .lz4, .qcow2, .vhdx, .vhd, .udif, .sparseImage:
            throw ImageError.unsupported("unsupported image format")   // unreachable: detect() throws first
        }
    }
}
