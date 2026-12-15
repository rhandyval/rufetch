import Foundation
import Testing
@testable import RufEtchCore

private let xzTool = "/opt/homebrew/bin/xz"

@Test func gzipRoundTrip() throws {
    let dir = try TestDir()
    let data = try dir.writeRandom("a.img", count: 2_500_000)
    try run("/usr/bin/gzip", ["-k", dir.path("a.img")])
    let r = DecodingReader(source: try FileImageReader(path: dir.path("a.img.gz")),
                           codec: try ZlibCodec(windowBits: 15 + 32))
    #expect(r.uncompressedSize == nil)
    #expect(try readAll(r) == data)
    #expect(r.sourceConsumed == r.sourceSize)
}

@Test func multiMemberGzip() throws {
    let dir = try TestDir()
    let a = try dir.writeRandom("a", count: 100_000, seed: 1)
    let b = try dir.writeRandom("b", count: 50_000, seed: 2)
    try run("/usr/bin/gzip", [dir.path("a"), dir.path("b")])
    var joined = try Data(contentsOf: URL(fileURLWithPath: dir.path("a.gz")))
    joined.append(try Data(contentsOf: URL(fileURLWithPath: dir.path("b.gz"))))
    try joined.write(to: URL(fileURLWithPath: dir.path("ab.gz")))
    let r = DecodingReader(source: try FileImageReader(path: dir.path("ab.gz")),
                           codec: try ZlibCodec(windowBits: 15 + 32))
    #expect(try readAll(r) == a + b)
}

@Test func truncatedGzipThrows() throws {
    let dir = try TestDir()
    try dir.writeRandom("a.img", count: 500_000)
    try run("/usr/bin/gzip", ["-k", dir.path("a.img")])
    let full = try Data(contentsOf: URL(fileURLWithPath: dir.path("a.img.gz")))
    try full.prefix(full.count / 2).write(to: URL(fileURLWithPath: dir.path("cut.gz")))
    let r = DecodingReader(source: try FileImageReader(path: dir.path("cut.gz")),
                           codec: try ZlibCodec(windowBits: 15 + 32))
    #expect(throws: ImageError.self) { try readAll(r) }
}

@Test func bzip2RoundTrip() throws {
    let dir = try TestDir()
    let data = try dir.writeRandom("a.img", count: 1_200_000)
    try run("/usr/bin/bzip2", ["-k", dir.path("a.img")])
    let r = DecodingReader(source: try FileImageReader(path: dir.path("a.img.bz2")), codec: try Bzip2Codec())
    #expect(try readAll(r) == data)
}

@Test(.enabled(if: FileManager.default.isExecutableFile(atPath: xzTool)))
func xzRoundTrip() throws {
    let dir = try TestDir()
    let data = try dir.writeRandom("a.img", count: 3_000_000)
    try run(xzTool, ["-k", "-T2", "--block-size=1MiB", dir.path("a.img")])
    let r = DecodingReader(source: try FileImageReader(path: dir.path("a.img.xz")), codec: try LzmaCodec())
    #expect(try readAll(r) == data)
}

@Test func gzipWithTrailingZerosIsAccepted() throws {
    let dir = try TestDir()
    let data = try dir.writeRandom("a.img", count: 100_000)
    try run("/usr/bin/gzip", ["-k", dir.path("a.img")])
    var gz = try Data(contentsOf: URL(fileURLWithPath: dir.path("a.img.gz")))
    gz.append(Data(count: 1_000_000))
    try gz.write(to: URL(fileURLWithPath: dir.path("pad.gz")))
    let r = DecodingReader(source: try FileImageReader(path: dir.path("pad.gz")),
                           codec: try ZlibCodec(windowBits: 15 + 32))
    #expect(try readAll(r) == data)
}

@Test func memberAfterZeroPaddingThrows() throws {
    let dir = try TestDir()
    try dir.writeRandom("a", count: 100_000, seed: 1)
    try dir.writeRandom("b", count: 50_000, seed: 2)
    try run("/usr/bin/gzip", [dir.path("a"), dir.path("b")])
    var gz = try Data(contentsOf: URL(fileURLWithPath: dir.path("a.gz")))
    gz.append(Data(count: 3_000_000))
    gz.append(try Data(contentsOf: URL(fileURLWithPath: dir.path("b.gz"))))
    try gz.write(to: URL(fileURLWithPath: dir.path("bad.gz")))
    let r = DecodingReader(source: try FileImageReader(path: dir.path("bad.gz")),
                           codec: try ZlibCodec(windowBits: 15 + 32))
    #expect(throws: ImageError.self) { try readAll(r) }
}
