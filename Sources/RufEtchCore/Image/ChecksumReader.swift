import CZlib
import Foundation

/// Verifies the CRC32 and size of a stream once it ends.
final class ChecksumReader: ImageReader {
    private let inner: ImageReader
    private let expectedCRC: UInt32
    private let expectedSize: UInt64
    private var crc: uLong = 0
    private var total: UInt64 = 0

    var uncompressedSize: UInt64? { inner.uncompressedSize }
    var sourceSize: UInt64 { inner.sourceSize }
    var sourceConsumed: UInt64 { inner.sourceConsumed }

    init(inner: ImageReader, expectedCRC: UInt32, expectedSize: UInt64) {
        self.inner = inner
        self.expectedCRC = expectedCRC
        self.expectedSize = expectedSize
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let n = try inner.read(into: buffer)
        if n > 0 {
            crc = CZlib.crc32(crc, buffer.baseAddress?.assumingMemoryBound(to: Bytef.self), uInt(n))
            total += UInt64(n)
        } else if buffer.count > 0 {
            if total != expectedSize { throw ImageError.corrupt("archive entry has the wrong size") }
            if UInt32(truncatingIfNeeded: crc) != expectedCRC {
                throw ImageError.corrupt("checksum mismatch in archive entry")
            }
        }
        return n
    }
}
