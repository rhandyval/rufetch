import Foundation
import Testing
@testable import RufEtchCore

/// Reads an ImageReader to the end using an odd buffer size.
func readAll(_ reader: ImageReader, bufferSize: Int = 70_001) throws -> Data {
    var out = Data()
    let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 16)
    defer { buf.deallocate() }
    while true {
        let n = try reader.read(into: buf)
        if n == 0 { return out }
        out.append(contentsOf: UnsafeRawBufferPointer(rebasing: buf[0..<n]))
    }
}

@Test func fileReaderReadsWholeFile() throws {
    let dir = try TestDir()
    let data = try dir.writeRandom("a.img", count: 300_000)
    let r = try FileImageReader(path: dir.path("a.img"))
    #expect(r.uncompressedSize == 300_000)
    #expect(r.sourceSize == 300_000)
    #expect(try readAll(r) == data)
    #expect(r.sourceConsumed == 300_000)
}

@Test func fileReaderReadsRange() throws {
    let dir = try TestDir()
    let data = try dir.writeRandom("a.img", count: 10_000)
    let r = try FileImageReader(path: dir.path("a.img"), offset: 1_000, length: 2_500)
    #expect(r.uncompressedSize == 2_500)
    #expect(try readAll(r, bufferSize: 999) == data.subdata(in: 1_000..<3_500))
}

@Test func fileReaderPeekDoesNotAdvance() throws {
    let dir = try TestDir()
    let data = try dir.writeRandom("a.img", count: 100)
    let r = try FileImageReader(path: dir.path("a.img"))
    #expect(try r.peek(6) == [UInt8](data.prefix(6)))
    #expect(try readAll(r) == data)
}

@Test func missingFileThrows() {
    #expect(throws: ImageError.self) { try FileImageReader(path: "/nonexistent/x.img") }
}

@Test func detectsFormats() {
    #expect(ImageFormat.detect(header: [0x1F, 0x8B, 8, 0, 0, 0]) == .gzip)
    #expect(ImageFormat.detect(header: Array("BZh91A".utf8)) == .bzip2)
    #expect(ImageFormat.detect(header: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) == .xz)
    #expect(ImageFormat.detect(header: [0x50, 0x4B, 0x03, 0x04, 0, 0]) == .zip)
    #expect(ImageFormat.detect(header: [0x33, 0xC0, 0x8E, 0xD0, 0, 0]) == .raw)
    #expect(ImageFormat.detect(header: []) == .raw)
}

@Test func truncatedFileThrows() throws {
    let dir = try TestDir()
    try dir.writeRandom("a.img", count: 10_000)
    let r = try FileImageReader(path: dir.path("a.img"))
    #expect(truncate(dir.path("a.img"), 100) == 0)
    #expect(throws: ImageError.self) { try readAll(r) }
}
