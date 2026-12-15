import Foundation

/// One decompression algorithm, driven by `DecodingReader`.
public protocol StreamCodec: AnyObject {
    /// Decodes as much as fits. `final` is true when no more input will follow.
    func process(input: UnsafeRawBufferPointer, output: UnsafeMutableRawBufferPointer,
                 final: Bool) throws -> (consumed: Int, produced: Int, streamEnd: Bool)
    /// Prepares for a following concatenated stream (multi-member gzip, pbzip2).
    func reset() throws
}

/// Decompresses a source reader on the fly.
public final class DecodingReader: ImageReader {
    private let source: ImageReader
    private let codec: StreamCodec
    private let input: UnsafeMutableRawBufferPointer
    private var inStart = 0
    private var inEnd = 0
    private var sourceEOF = false
    private var finished = false
    private let knownSize: UInt64?

    public var uncompressedSize: UInt64? { knownSize }
    public var sourceSize: UInt64 { source.sourceSize }
    public var sourceConsumed: UInt64 { source.sourceConsumed }

    public init(source: ImageReader, codec: StreamCodec, uncompressedSize: UInt64? = nil,
                inputBufferSize: Int = 1 << 20) {
        self.source = source
        self.codec = codec
        self.knownSize = uncompressedSize
        self.input = .allocate(byteCount: inputBufferSize, alignment: 16)
    }

    deinit { input.deallocate() }

    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard buffer.count > 0 else { return 0 }
        while !finished {
            if inStart == inEnd { try fill() }
            let pending = UnsafeRawBufferPointer(rebasing: input[inStart..<inEnd])
            let r = try codec.process(input: pending, output: buffer, final: sourceEOF)
            inStart += r.consumed
            if r.streamEnd {
                if inStart == inEnd { try fill() }
                if inStart == inEnd {
                    finished = true
                } else if pendingIsZeroPadding() {
                    try skipZeroPaddingToEnd()
                    finished = true
                } else {
                    try codec.reset()
                }
            } else if r.produced == 0 && r.consumed == 0 {
                if sourceEOF { throw ImageError.corrupt("unexpected end of compressed data") }
                let pendingBefore = inEnd - inStart
                try fill()
                if !sourceEOF && inEnd - inStart == pendingBefore {
                    throw ImageError.corrupt("the decoder stopped making progress")
                }
            }
            if r.produced > 0 { return r.produced }
        }
        return 0
    }

    /// Moves unread input to the front and reads more from the source.
    private func fill() throws {
        if inStart > 0 {
            let count = inEnd - inStart
            if count > 0, let base = input.baseAddress {
                memmove(base, base + inStart, count)
            }
            inStart = 0
            inEnd = count
        }
        guard !sourceEOF, inEnd < input.count else { return }
        let n = try source.read(into: UnsafeMutableRawBufferPointer(rebasing: input[inEnd...]))
        if n == 0 { sourceEOF = true } else { inEnd += n }
    }

    /// Accepts zeros after the last stream only if nothing else follows them.
    private func skipZeroPaddingToEnd() throws {
        while true {
            guard pendingIsZeroPadding() else {
                throw ImageError.corrupt("unexpected data after the end of the compressed stream")
            }
            inStart = inEnd
            try fill()
            if inStart == inEnd { return }
        }
    }

    /// Some tools pad compressed files with zeros after the last stream.
    private func pendingIsZeroPadding() -> Bool {
        input[inStart..<inEnd].allSatisfy { $0 == 0 }
    }
}
