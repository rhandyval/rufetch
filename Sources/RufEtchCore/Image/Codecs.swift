import CBzip2
import Compression
import CZlib
import Foundation

/// zlib inflate. `windowBits` 15+32 auto-detects gzip/zlib headers; -15 is raw deflate (zip).
public final class ZlibCodec: StreamCodec {
    private var stream = z_stream()
    private let windowBits: Int32

    public init(windowBits: Int32) throws {
        self.windowBits = windowBits
        try start()
    }

    deinit { inflateEnd(&stream) }

    private func start() throws {
        stream = z_stream()
        let rc = inflateInit2_(&stream, windowBits, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
        guard rc == Z_OK else { throw ImageError.corrupt("cannot start inflate (\(rc))") }
    }

    public func reset() throws {
        inflateEnd(&stream)
        try start()
    }

    public func process(input: UnsafeRawBufferPointer, output: UnsafeMutableRawBufferPointer,
                        final: Bool) throws -> (consumed: Int, produced: Int, streamEnd: Bool) {
        stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress?.assumingMemoryBound(to: Bytef.self))
        stream.avail_in = uInt(input.count)
        stream.next_out = output.baseAddress?.assumingMemoryBound(to: Bytef.self)
        stream.avail_out = uInt(output.count)
        let rc = inflate(&stream, Z_NO_FLUSH)
        let consumed = input.count - Int(stream.avail_in)
        let produced = output.count - Int(stream.avail_out)
        switch rc {
        case Z_STREAM_END: return (consumed, produced, true)
        case Z_OK, Z_BUF_ERROR: return (consumed, produced, false)
        default: throw ImageError.corrupt("deflate error \(rc)")
        }
    }
}

public final class Bzip2Codec: StreamCodec {
    private var stream = bz_stream()

    public init() throws { try start() }

    deinit { BZ2_bzDecompressEnd(&stream) }

    private func start() throws {
        stream = bz_stream()
        let rc = BZ2_bzDecompressInit(&stream, 0, 0)
        guard rc == BZ_OK else { throw ImageError.corrupt("cannot start bzip2 (\(rc))") }
    }

    public func reset() throws {
        BZ2_bzDecompressEnd(&stream)
        try start()
    }

    public func process(input: UnsafeRawBufferPointer, output: UnsafeMutableRawBufferPointer,
                        final: Bool) throws -> (consumed: Int, produced: Int, streamEnd: Bool) {
        stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress?.assumingMemoryBound(to: CChar.self))
        stream.avail_in = UInt32(input.count)
        stream.next_out = output.baseAddress?.assumingMemoryBound(to: CChar.self)
        stream.avail_out = UInt32(output.count)
        let rc = BZ2_bzDecompress(&stream)
        let consumed = input.count - Int(stream.avail_in)
        let produced = output.count - Int(stream.avail_out)
        switch rc {
        case BZ_STREAM_END: return (consumed, produced, true)
        case BZ_OK: return (consumed, produced, false)
        default: throw ImageError.corrupt("bzip2 error \(rc)")
        }
    }
}

/// `.xz` via Apple's Compression framework (COMPRESSION_LZMA reads the xz container).
public final class LzmaCodec: StreamCodec {
    private var stream: compression_stream
    private let dummy: UnsafeMutablePointer<UInt8>

    public init() throws {
        let d = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        dummy = d
        stream = compression_stream(dst_ptr: d, dst_size: 0, src_ptr: UnsafePointer(d), src_size: 0, state: nil)
        try start()
    }

    deinit {
        compression_stream_destroy(&stream)
        dummy.deallocate()
    }

    private func start() throws {
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA)
                == COMPRESSION_STATUS_OK else { throw ImageError.corrupt("cannot start xz decoder") }
    }

    public func reset() throws {
        compression_stream_destroy(&stream)
        try start()
    }

    public func process(input: UnsafeRawBufferPointer, output: UnsafeMutableRawBufferPointer,
                        final: Bool) throws -> (consumed: Int, produced: Int, streamEnd: Bool) {
        stream.src_ptr = input.baseAddress?.assumingMemoryBound(to: UInt8.self) ?? UnsafePointer(dummy)
        stream.src_size = input.count
        stream.dst_ptr = output.baseAddress!.assumingMemoryBound(to: UInt8.self)
        stream.dst_size = output.count
        let flags = final ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
        let status = compression_stream_process(&stream, flags)
        let consumed = input.count - stream.src_size
        let produced = output.count - stream.dst_size
        switch status {
        case COMPRESSION_STATUS_END: return (consumed, produced, true)
        case COMPRESSION_STATUS_OK: return (consumed, produced, false)
        default: throw ImageError.corrupt("xz data error")
        }
    }
}
