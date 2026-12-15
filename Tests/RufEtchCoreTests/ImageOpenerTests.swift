import Foundation
import Testing
@testable import RufEtchCore

@Test func opensEveryFormatToTheSameBytes() throws {
    let dir = try TestDir()
    let data = try dir.writeRandom("a.img", count: 777_777)
    try run("/usr/bin/gzip", ["-k", dir.path("a.img")])
    try run("/usr/bin/bzip2", ["-k", dir.path("a.img")])
    try run("/usr/bin/zip", ["-q", "a.zip", "a.img"], cwd: dir.url)
    var cases: [(String, ImageFormat)] = [("a.img", .raw), ("a.img.gz", .gzip), ("a.img.bz2", .bzip2), ("a.zip", .zip)]
    if FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/xz") {
        try run("/opt/homebrew/bin/xz", ["-k", dir.path("a.img")])
        cases.append(("a.img.xz", .xz))
    }
    for (name, format) in cases {
        #expect(try ImageOpener.format(ofFileAt: dir.path(name)) == format)
        #expect(try readAll(try ImageOpener.open(path: dir.path(name))) == data, "\(name)")
    }
}

@Test(arguments: [
    ("zstd", [0x28, 0xB5, 0x2F, 0xFD] as [UInt8], "zstd"),
    ("7z", [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C], "7z"),
    ("rar", [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07], "RAR"),
    ("lz4", [0x04, 0x22, 0x4D, 0x18], "LZ4"),
    ("qcow2", [0x51, 0x46, 0x49, 0xFB], "QCOW2"),
    ("vhdx", Array("vhdxfile".utf8), "VHDX"),
    ("vhd", Array("conectix".utf8), "VHD"),
    ("sparseimage", Array("sprs".utf8), "Apple sparse image"),
])
func refusesUnsupportedFormats(name: String, magic: [UInt8], label: String) throws {
    let dir = try TestDir()
    var bytes = magic
    bytes += [UInt8](repeating: 0, count: 4096)
    try Data(bytes).write(to: dir.url.appendingPathComponent("x.\(name)"))
    let expected = ImageError.unsupported("\(label) images are not supported yet")
    #expect(throws: expected) { try ImageOpener.format(ofFileAt: dir.path("x.\(name)")) }
    #expect(throws: expected) { _ = try ImageOpener.open(path: dir.path("x.\(name)")) }
}

@Test func refusesAppleDiskImageByTrailer() throws {
    let dir = try TestDir()
    var bytes = [UInt8](repeating: 0x41, count: 4096)
    bytes += Array("koly".utf8) + [UInt8](repeating: 0, count: 508)
    try Data(bytes).write(to: dir.url.appendingPathComponent("x.dmg"))
    let expected = ImageError.unsupported("Apple disk image (.dmg) images are not supported yet")
    #expect(throws: expected) { try ImageOpener.format(ofFileAt: dir.path("x.dmg")) }
    #expect(throws: expected) { _ = try ImageOpener.open(path: dir.path("x.dmg")) }
}

@Test func fixedVhdFooterOnlyStaysRaw() throws {
    let dir = try TestDir()
    var bytes = [UInt8](repeating: 0x55, count: 4096)
    bytes += Array("conectix".utf8) + [UInt8](repeating: 0, count: 504)
    try Data(bytes).write(to: dir.url.appendingPathComponent("fixed.vhd"))
    #expect(try ImageOpener.format(ofFileAt: dir.path("fixed.vhd")) == .raw)
    #expect(try readAll(try ImageOpener.open(path: dir.path("fixed.vhd"))) == Data(bytes))
}

@Test func tinyFilesAreStillRaw() throws {
    let dir = try TestDir()
    try Data([1, 2, 3]).write(to: dir.url.appendingPathComponent("t.img"))
    #expect(try ImageOpener.format(ofFileAt: dir.path("t.img")) == .raw)
}

@Test func compressedDmgIsDetectedAsUdifNotBzip2() throws {
    let dir = try TestDir()
    var bytes: [UInt8] = [0x42, 0x5A, 0x68, 0x39] + [UInt8](repeating: 1, count: 4096)
    bytes += Array("koly".utf8) + [UInt8](repeating: 0, count: 508)
    try Data(bytes).write(to: dir.url.appendingPathComponent("c.dmg"))
    #expect(ImageFormat.detect(header: Array(bytes.prefix(8)), trailer: Array(bytes.suffix(512))) == .udif)
    #expect(throws: ImageError.unsupported("Apple disk image (.dmg) images are not supported yet")) {
        try ImageOpener.format(ofFileAt: dir.path("c.dmg"))
    }
}
