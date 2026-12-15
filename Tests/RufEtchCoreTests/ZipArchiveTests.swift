import Foundation
import Testing
@testable import RufEtchCore

private func makeZip(_ dir: TestDir, _ args: [String]) throws -> String {
    try run("/usr/bin/zip", ["-q"] + args, cwd: dir.url)
    return dir.path(args.first { $0.hasSuffix(".zip") }!)
}

@Test func picksImageEntryAndInflates() throws {
    let dir = try TestDir()
    let data = try dir.writeRandom("a.img", count: 1_000_000)
    try dir.writeRandom("readme.txt", count: 2_000_000, seed: 9)   // bigger, but not an image
    let zip = try ZipArchive(path: try makeZip(dir, ["x.zip", "a.img", "readme.txt"]))
    #expect(zip.entries.count == 2)
    #expect(try zip.imageEntry().name == "a.img")
    let r = try zip.openImage()
    #expect(r.uncompressedSize == 1_000_000)
    #expect(try readAll(r) == data)
}

@Test func storedEntry() throws {
    let dir = try TestDir()
    let data = try dir.writeRandom("disk.iso", count: 300_000)
    let zip = try ZipArchive(path: try makeZip(dir, ["-0", "s.zip", "disk.iso"]))
    #expect(try zip.imageEntry().method == 0)
    #expect(try readAll(try zip.openImage()) == data)
}

@Test func zip64Entry() throws {
    let dir = try TestDir()
    let data = try dir.writeRandom("big.img", count: 400_000)
    let zip = try ZipArchive(path: try makeZip(dir, ["-fz", "z64.zip", "big.img"]))
    #expect(try readAll(try zip.openImage()) == data)
}

@Test func fallsBackToLargestFile() throws {
    let dir = try TestDir()
    try dir.writeRandom("small.dat", count: 10)
    let data = try dir.writeRandom("large.dat", count: 50_000)
    let zip = try ZipArchive(path: try makeZip(dir, ["f.zip", "small.dat", "large.dat"]))
    #expect(try readAll(try zip.openImage()) == data)
}

@Test func archiveWithoutFilesThrows() throws {
    let dir = try TestDir()
    try FileManager.default.createDirectory(at: dir.url.appendingPathComponent("empty"),
                                            withIntermediateDirectories: true)
    let zip = try ZipArchive(path: try makeZip(dir, ["-r", "e.zip", "empty"]))
    #expect(throws: ImageError.noImageInArchive) { try zip.imageEntry() }
}

@Test func notAZipThrows() throws {
    let dir = try TestDir()
    try dir.writeRandom("junk.zip", count: 1_000)
    #expect(throws: ImageError.self) { try ZipArchive(path: dir.path("junk.zip")) }
}

/// Text-like data that zip really deflates (random bytes would be stored).
private func writeCompressible(_ dir: TestDir, _ name: String, count: Int) throws -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    var state: UInt64 = 7
    for i in 0..<count {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        bytes[i] = UInt8(ascii: "a") + UInt8((state >> 60) & 0x7)   // 8-letter alphabet
    }
    let data = Data(bytes)
    try data.write(to: dir.url.appendingPathComponent(name))
    return data
}

@Test func deflatedEntryRoundTrips() throws {
    let dir = try TestDir()
    let data = try writeCompressible(dir, "a.img", count: 1_000_000)
    let zip = try ZipArchive(path: try makeZip(dir, ["d.zip", "a.img"]))
    let entry = try zip.imageEntry()
    #expect(entry.method == 8)
    #expect(entry.compressedSize < entry.uncompressedSize)
    #expect(try readAll(try zip.openImage()) == data)
}

private func flipByte(_ path: String, at offset: Int) throws {
    var d = try Data(contentsOf: URL(fileURLWithPath: path))
    d[offset] ^= 0xFF
    try d.write(to: URL(fileURLWithPath: path))
}

@Test func corruptStoredEntryThrows() throws {
    let dir = try TestDir()
    try dir.writeRandom("disk.iso", count: 300_000)
    let path = try makeZip(dir, ["-0", "s.zip", "disk.iso"])
    try flipByte(path, at: 150_000)
    let zip = try ZipArchive(path: path)
    #expect(throws: ImageError.self) { try readAll(try zip.openImage()) }
}

@Test func corruptDeflateEntryThrows() throws {
    let dir = try TestDir()
    _ = try writeCompressible(dir, "disk.iso", count: 300_000)
    let path = try makeZip(dir, ["d.zip", "disk.iso"])
    #expect(try ZipArchive(path: path).imageEntry().method == 8)
    let size = try FileManager.default.attributesOfItem(atPath: path)[.size] as! Int
    try flipByte(path, at: size / 2)
    let zip = try ZipArchive(path: path)
    #expect(throws: ImageError.self) { try readAll(try zip.openImage()) }
}

@Test func hostileOffsetsThrow() throws {
    let dir = try TestDir()
    try dir.writeRandom("a.img", count: 1_000)
    let path = try makeZip(dir, ["h.zip", "a.img"])
    var d = try Data(contentsOf: URL(fileURLWithPath: path))
    let sig: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
    let eocd = (0...(d.count - 4)).reversed().first { Array(d[$0..<$0 + 4]) == sig }!
    d.replaceSubrange((eocd + 12)..<(eocd + 16), with: [0xFF, 0xFF, 0xFF, 0xFF])
    d.replaceSubrange((eocd + 16)..<(eocd + 20), with: [0xF0, 0xFF, 0xFF, 0xFF])
    try d.write(to: URL(fileURLWithPath: path))
    #expect(throws: ImageError.self) { try ZipArchive(path: path) }
}
