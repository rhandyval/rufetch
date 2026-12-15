import Foundation

/// A sequential stream of image bytes, possibly decompressed on the fly.
public protocol ImageReader: AnyObject {
    /// Size of the image as it will be written, if known up front.
    var uncompressedSize: UInt64? { get }
    /// Size of the file being read and how much of it was consumed. Used for
    /// progress when `uncompressedSize` is nil.
    var sourceSize: UInt64 { get }
    var sourceConsumed: UInt64 { get }
    /// Reads up to `buffer.count` bytes. Returns 0 at the end of the image.
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int
}

public enum ImageError: Error, Equatable, CustomStringConvertible {
    case cannotOpen(String)
    case readFailed(String)
    case corrupt(String)
    case unsupported(String)
    case noImageInArchive

    public var description: String {
        switch self {
        case .cannotOpen(let s): return "Cannot open image: \(s)"
        case .readFailed(let s): return "Cannot read image: \(s)"
        case .corrupt(let s): return "The image is damaged: \(s)"
        case .unsupported(let s): return "Unsupported image: \(s)"
        case .noImageInArchive: return "The archive does not contain a disk image."
        }
    }
}

/// Reads a file, or a byte range of it, with `pread`.
public final class FileImageReader: ImageReader {
    private let fd: Int32
    private let start: UInt64
    private let length: UInt64
    private var position: UInt64 = 0

    public var uncompressedSize: UInt64? { length }
    public var sourceSize: UInt64 { length }
    public var sourceConsumed: UInt64 { position }

    /// `noCache` keeps a long sequential read from flooding the page cache.
    public init(path: String, offset: UInt64 = 0, length: UInt64? = nil, noCache: Bool = false) throws {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw ImageError.cannotOpen("\(path): \(String(cString: strerror(errno)))") }
        if noCache { _ = fcntl(fd, F_NOCACHE, 1) }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            close(fd)
            throw ImageError.cannotOpen(path)
        }
        let fileSize = UInt64(st.st_size)
        self.fd = fd
        self.start = min(offset, fileSize)
        self.length = min(length ?? fileSize, fileSize - self.start)
    }

    deinit { close(fd) }

    /// Returns the first `count` bytes of the range without moving the position.
    public func peek(_ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: min(count, Int(length)))
        let n = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(start)) }
        guard n >= 0 else { throw ImageError.readFailed(String(cString: strerror(errno))) }
        return Array(bytes.prefix(n))
    }

    /// Returns the last `count` bytes of the range.
    public func peekTrailer(_ count: Int) throws -> [UInt8] {
        let n = min(count, Int(length))
        var bytes = [UInt8](repeating: 0, count: n)
        let got = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(start + length - UInt64(n))) }
        guard got >= 0 else { throw ImageError.readFailed(String(cString: strerror(errno))) }
        return Array(bytes.prefix(got))
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let wanted = Int(min(UInt64(buffer.count), length - position))
        guard wanted > 0 else { return 0 }
        let n = pread(fd, buffer.baseAddress, wanted, off_t(start + position))
        guard n >= 0 else { throw ImageError.readFailed(String(cString: strerror(errno))) }
        if n == 0 { throw ImageError.readFailed("unexpected end of file (was the image changed while reading?)") }
        position += UInt64(n)
        return n
    }
}
