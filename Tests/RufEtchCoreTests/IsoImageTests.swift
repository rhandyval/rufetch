import Foundation
import Testing
@testable import RufEtchCore

private func isoHeader(label: String? = "MY_DISC", udf: Bool = false, mbr: Bool = false) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: IsoImage.headerLength)
    if let label {
        let pvd = 16 * 2048
        bytes[pvd] = 1
        bytes.replaceSubrange((pvd + 1)..<(pvd + 6), with: Array("CD001".utf8))
        let padded = Array(label.utf8) + [UInt8](repeating: 0x20, count: 32 - label.utf8.count)
        bytes.replaceSubrange((pvd + 40)..<(pvd + 72), with: padded)
    }
    if udf {
        bytes.replaceSubrange((18 * 2048 + 1)..<(18 * 2048 + 6), with: Array("NSR02".utf8))
    }
    if mbr {
        bytes[446 + 4] = 0x17
        bytes.putLE32(100, at: 446 + 12)
        bytes[510] = 0x55
        bytes[511] = 0xAA
    }
    return bytes
}

@Test func detectsIso9660WithLabel() throws {
    let info = try #require(IsoImage.inspect(bytes: isoHeader()))
    #expect(info.volumeLabel == "MY_DISC")
    #expect(!info.hasUDF)
    #expect(!info.isHybrid)
}

@Test func detectsUdfAndHybrid() throws {
    let info = try #require(IsoImage.inspect(bytes: isoHeader(udf: true, mbr: true)))
    #expect(info.hasUDF)
    #expect(info.isHybrid)
    #expect(try #require(IsoImage.inspect(bytes: isoHeader(label: nil, udf: true))).volumeLabel == "")
}

@Test func signatureWithEmptyEntriesIsNotHybrid() throws {
    var bytes = isoHeader()
    bytes[510] = 0x55
    bytes[511] = 0xAA
    #expect(try #require(IsoImage.inspect(bytes: bytes)).isHybrid == false)
}

@Test func rejectsNonIso() {
    #expect(IsoImage.inspect(bytes: [UInt8](repeating: 0, count: IsoImage.headerLength)) == nil)
    #expect(IsoImage.inspect(bytes: [UInt8](repeating: 0, count: 100)) == nil)
}

@Test func littleEndianRoundTrip() {
    var bytes = [UInt8](repeating: 0, count: 16)
    bytes.putLE16(0xBEEF, at: 0)
    bytes.putLE32(0xDEAD_BEEF, at: 2)
    bytes.putLE64(0x0102_0304_0506_0708, at: 6)
    #expect(bytes.le16(0) == 0xBEEF)
    #expect(bytes.le32(2) == 0xDEAD_BEEF)
    #expect(bytes.le64(6) == 0x0102_0304_0506_0708)
    #expect(bytes[6] == 0x08)
    #expect(bytes[0] == 0xEF && bytes[2] == 0xEF && bytes[5] == 0xDE)
}

@Test func detectsHdiutilIso() throws {
    let dir = try TestDir()
    let tree = dir.url.appendingPathComponent("tree")
    try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
    try Data("hello".utf8).write(to: tree.appendingPathComponent("a.txt"))
    let iso = dir.path("t.iso")
    try run("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-udf", "-iso-volume-name", "RFTEST",
                                 "-udf-volume-name", "RFTEST", "-o", iso, tree.path])
    let info = try #require(try IsoImage.inspect(path: iso))
    #expect(info.volumeLabel == "RFTEST")
    #expect(info.hasUDF)
    #expect(!info.isHybrid)
}
