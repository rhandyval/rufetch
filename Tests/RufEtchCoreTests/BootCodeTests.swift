import CryptoKit
import Foundation
import Testing
@testable import RufEtchCore

@Test func bootCodeArraysHaveExpectedSizes() {
    #expect(BootCode.mbr.count == 440)
    #expect(BootCode.fat32Jump == [0xEB, 0x58, 0x90] + Array("MSWIN4.1".utf8))
    #expect(BootCode.fat32PE0x52.count == 923)
    #expect(BootCode.fat32PE0x3F0.count == 528)
    #expect(BootCode.fat32PE0x1800.count == 512)
}

private func sha(_ b: [UInt8]) -> String { SHA256.hash(data: b).map { String(format: "%02x", $0) }.joined() }

@Test func bootCodeArraysArePinnedByContent() {
    #expect(sha(BootCode.windows7MBR) == "59019b8b59cffb325855cdc7716d38f8ce2112b9b027f2f8516992e2e686525b")
    #expect(sha(BootCode.fat32Jump) == "e08eb0254294a42a6dc29fa094f8c6e4fee38513b4082deb81f305b2c31e5531")
    #expect(sha(BootCode.fat32PE0x52) == "45fd3b18c1d320ea854fdfdcac06ef4d9ae846d84daa728f6fcdd0eeb3d6d7b1")
    #expect(sha(BootCode.fat32PE0x3F0) == "c412950968e5b783040d78831ebec5a33ea2cc51239c32dd92b7b8729a58c669")
    #expect(sha(BootCode.fat32PE0x1800) == "ed75f19c0705c18b3628db1e981e6c314f80009f791399abbf291513f7cbd9b4")
}

private func fakeFat32Region() -> [UInt8] {
    var r = [UInt8](repeating: 0, count: BootCode.fat32RegionLength)
    r.replaceSubrange(0..<3, with: [0xEB, 0x58, 0x90])
    r.putLE16(512, at: 0x0B)
    r.putLE32(2048, at: 0x1C)        // hidden sectors
    r.putLE16(6, at: 0x32)           // backup boot sector
    r[0x40] = 0
    r.putLE16(32, at: 0x0E)         // reserved sectors
    r.putLE16(1, at: 0x30)          // FSInfo sector
    r.replaceSubrange(0x47..<0x52, with: Array("MYLABEL    ".utf8))
    r.replaceSubrange(0x52..<0x5A, with: Array("FAT32   ".utf8))
    r[0x1FE] = 0x55
    r[0x1FF] = 0xAA
    r.replaceSubrange(0x200..<0x204, with: Array("RRaA".utf8))
    r.replaceSubrange(0x3E4..<0x3E8, with: Array("rrAa".utf8))
    r.putLE32(123_456, at: 0x3E8)    // free clusters
    r.putLE32(77, at: 0x3EC)         // next free cluster
    return r
}

@Test func installsFat32BootRecordKeepingBpbAndFsInfo() throws {
    var region = fakeFat32Region()
    try BootCode.installFAT32BootRecord(into: &region)
    #expect(Array(region[0..<11]) == BootCode.fat32Jump)
    #expect(region.le32(0x1C) == 2048)
    #expect(region[0x40] == 0x80 && region[0xC40] == 0x80)   // boot code reads the drive number from the BPB
    let original = fakeFat32Region()
    #expect(Array(region[0x0B..<0x40]) == Array(original[0x0B..<0x40]))
    #expect(Array(region[0x41..<0x52]) == Array(original[0x41..<0x52]))
    #expect(Array(region[0x3F0..<0x400]) == Array(BootCode.fat32PE0x3F0[0..<0x10]))
    #expect(String(decoding: region[0x47..<0x52], as: UTF8.self) == "MYLABEL    ")
    #expect(Array(region[0x5A..<0x1FE]) == Array(BootCode.fat32PE0x52[(0x5A - 0x52)..<(0x1FE - 0x52)]))
    #expect(region.le32(0x3E8) == 123_456)
    #expect(region.le32(0x3EC) == 77)
    #expect(Array(region[0x400..<0x600]) == Array(BootCode.fat32PE0x3F0[0x10...]))
    #expect(Array(region[0x1800..<0x1A00]) == BootCode.fat32PE0x1800)
    #expect(Array(region[0xC00..<0x1200]) == Array(region[0..<0x600]))   // backup boot sectors 6–8
}

@Test func refusesNonFat32Regions() {
    var short = [UInt8](repeating: 0, count: 100)
    #expect(throws: BootCodeError.notFAT32) { try BootCode.installFAT32BootRecord(into: &short) }
    var fat16 = fakeFat32Region()
    fat16.replaceSubrange(0x52..<0x5A, with: Array("FAT16   ".utf8))
    #expect(throws: BootCodeError.notFAT32) { try BootCode.installFAT32BootRecord(into: &fat16) }
    var bigSectors = fakeFat32Region()
    bigSectors.putLE16(4096, at: 0x0B)
    #expect(throws: BootCodeError.unsupportedSectorSize(4096)) { try BootCode.installFAT32BootRecord(into: &bigSectors) }
}

@Test func skipsBackupMirrorWhenBackupSectorIsAbsent() throws {
    for backup: UInt16 in [0, 0xFFFF] {
        var region = fakeFat32Region()
        region.putLE16(backup, at: 0x32)
        try BootCode.installFAT32BootRecord(into: &region)
        #expect(region[0xC00..<0x1200].allSatisfy { $0 == 0 })
    }
}

@Test func refusesLayoutsTheTemplateCannotFit() {
    var zeroed = [UInt8](repeating: 0, count: BootCode.fat32RegionLength)
    #expect(throws: BootCodeError.notFAT32) { try BootCode.installFAT32BootRecord(into: &zeroed) }
    var fewReserved = fakeFat32Region()
    fewReserved.putLE16(12, at: 0x0E)
    #expect(throws: BootCodeError.notFAT32) { try BootCode.installFAT32BootRecord(into: &fewReserved) }
    var oddFSInfo = fakeFat32Region()
    oddFSInfo.putLE16(2, at: 0x30)
    #expect(throws: BootCodeError.notFAT32) { try BootCode.installFAT32BootRecord(into: &oddFSInfo) }
}
