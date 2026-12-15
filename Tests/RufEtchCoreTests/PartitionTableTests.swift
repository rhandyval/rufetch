import Foundation
import Testing
@testable import RufEtchCore

private let gib: UInt64 = 1 << 30

@Test func crc32MatchesStandardCheckValue() {
    #expect(PartitionLayout.crc32(Array("123456789".utf8)) == 0xCBF4_3926)
}

@Test func mbrLayoutFillsDriveFromOneMiB() throws {
    let total = 64 * gib / 512
    let code = [UInt8](repeating: 0x90, count: 440)
    let layout = try PartitionLayout.make(scheme: .mbr, sectorSize: 512, totalSectors: total, name: "WIN11",
                                                     bootCode: code, diskSignature: 0x1234_5678)
    #expect(layout.startLBA == 2048)
    #expect(layout.sectorCount == total - 2048)
    let writes = layout.writes()
    #expect(writes.count == 1)
    let mbr = writes[0].bytes
    #expect(writes[0].offset == 0)
    #expect(mbr.count == 512)
    #expect(Array(mbr[0..<440]) == code)
    #expect(mbr.le32(440) == 0x1234_5678)
    #expect(Array(mbr[446..<450]) == [0x80, 32, 33, 0])   // active; CHS of LBA 2048 is 0/32/33
    #expect(mbr[450] == 0x0C)
    #expect(Array(mbr[451..<454]) == [0xFE, 0xFF, 0xFF])  // end is past cylinder 1023
    #expect(mbr.le32(454) == 2048)
    #expect(UInt64(mbr.le32(458)) == total - 2048)
    #expect(mbr[462..<510].allSatisfy { $0 == 0 })
    #expect(mbr[510] == 0x55 && mbr[511] == 0xAA)
}

@Test func layoutRefusesWhatItCannotDo() {
    let code = [UInt8](repeating: 0, count: 440)
    #expect(throws: PartitionError.driveTooLargeForMBR) {
        try PartitionLayout.make(scheme: .mbr, sectorSize: 512, totalSectors: 3 * 1024 * gib / 512, name: "X")
    }
    #expect(throws: PartitionError.biosBootNeedsMBR) {
        try PartitionLayout.make(scheme: .gpt, sectorSize: 512, totalSectors: 1 << 21, name: "X", bootCode: code)
    }
    #expect(throws: PartitionError.biosBootNeeds512ByteSectors) {
        try PartitionLayout.make(scheme: .mbr, sectorSize: 4096, totalSectors: 1 << 18, name: "X", bootCode: code)
    }
    #expect(throws: PartitionError.driveTooSmall) {
        try PartitionLayout.make(scheme: .mbr, sectorSize: 512, totalSectors: 3000, name: "X")
    }
    #expect(throws: PartitionError.unsupportedSectorSize(520)) {
        try PartitionLayout.make(scheme: .gpt, sectorSize: 520, totalSectors: 1 << 21, name: "X")
    }
}

@Test func chsMatchesFdisk() {
    #expect(PartitionLayout.chs(8_388_607) == [0x2A, 0xA0, 0x0A])
    #expect(PartitionLayout.chs(1) == [0, 2, 0])
}

@Test func gpt4KBackupPlacement() throws {
    let total: UInt64 = 262_144
    let layout = try PartitionLayout.make(scheme: .gpt, sectorSize: 4096, totalSectors: total, name: "X")
    let w = layout.writes()
    #expect(w[4].offset == (total - 1) * 4096 && w[3].offset == (total - 5) * 4096)
    let primary = w[1].bytes, entries = w[2].bytes, backup = w[4].bytes
    #expect(backup.le64(72) == total - 5 && primary.le64(48) == total - 6 && backup.le64(48) == total - 6)
    for header in [primary, backup] {
        var zeroed = Array(header[0..<92])
        zeroed.putLE32(0, at: 16)
        #expect(header.le32(16) == PartitionLayout.crc32(zeroed))
        #expect(header.le32(88) == PartitionLayout.crc32(entries))
    }
}

@Test(arguments: [512, 4096])
func gptLayoutHasValidPrimaryAndBackup(sectorSize: Int) throws {
    let ss = UInt64(sectorSize)
    let total = gib / ss
    let es = 16_384 / ss   // entry-array sectors
    let align = (1 << 20) / ss
    let layout = try PartitionLayout.make(scheme: .gpt, sectorSize: sectorSize, totalSectors: total, name: "WIN11")
    #expect(layout.startLBA == align)
    #expect(layout.startLBA + layout.sectorCount == (total - 1 - es) / align * align)   // last usable aligned down to 1 MiB
    let writes = layout.writes()
    #expect(writes.map(\.offset) == [0, ss, 2 * ss, (total - 1 - es) * ss, (total - 1) * ss])
    let pmbr = writes[0].bytes
    #expect(pmbr[446] == 0)
    #expect(pmbr[446 + 4] == 0xEE)
    #expect(pmbr.le32(446 + 8) == 1)
    #expect(UInt64(pmbr.le32(446 + 12)) == total - 1)
    #expect(pmbr[0..<440].allSatisfy { $0 == 0 })
    let primary = writes[1].bytes, entries = writes[2].bytes, backup = writes[4].bytes
    #expect(Array(primary[0..<8]) == Array("EFI PART".utf8))
    #expect(primary.le64(24) == 1 && primary.le64(32) == total - 1)
    #expect(primary.le64(40) == 2 + es && primary.le64(48) == total - 2 - es)
    #expect(primary.le64(72) == 2)
    #expect(primary.le32(80) == 128 && primary.le32(84) == 128)
    #expect(backup.le64(24) == total - 1 && backup.le64(32) == 1 && backup.le64(72) == total - 1 - es)
    #expect(writes[3].bytes == entries)
    #expect(entries.count == 16_384)
    for header in [primary, backup] {
        var zeroed = Array(header[0..<92])
        zeroed.putLE32(0, at: 16)
        #expect(header.le32(16) == PartitionLayout.crc32(zeroed))
        #expect(header.le32(88) == PartitionLayout.crc32(entries))
    }
    #expect(Array(entries[0..<16]) == [0xA2, 0xA0, 0xD0, 0xEB, 0xE5, 0xB9, 0x33, 0x44,
                                        0x87, 0xC0, 0x68, 0xB6, 0xB7, 0x26, 0x99, 0xC7])
    #expect(entries.le64(32) == align && entries.le64(40) == layout.startLBA + layout.sectorCount - 1)
    #expect(String(decoding: (0..<5).map { entries.le16(56 + 2 * $0) }, as: UTF16.self) == "WIN11")
    #expect(entries[128..<256].allSatisfy { $0 == 0 })
}

@Test func gptWith4KSectors() throws {
    let layout = try PartitionLayout.make(scheme: .gpt, sectorSize: 4096, totalSectors: 262_144, name: "X")
    #expect(layout.startLBA == 256)
    let writes = layout.writes()
    #expect(writes[0].bytes.count == 4096)
    #expect(writes[1].offset == 4096)
    #expect(writes[1].bytes.le64(40) == 6)   // 2 + 16 KiB of entries in 4 KiB sectors
}

@Test func fdiskReadsOurMbr() throws {
    let dir = try TestDir()
    let path = dir.path("disk.img")
    let total: UInt64 = 409_600
    FileManager.default.createFile(atPath: path, contents: nil)
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    try handle.truncate(atOffset: total * 512)
    for w in try PartitionLayout.make(scheme: .mbr, sectorSize: 512, totalSectors: total, name: "X").writes() {
        try handle.seek(toOffset: w.offset)
        try handle.write(contentsOf: Data(w.bytes))
    }
    try handle.close()
    let out = try run("/usr/sbin/fdisk", [path])
    #expect(out.contains("*1: 0C"))
    #expect(out.contains("2048 -"))
    #expect(out.contains("407552]"))
}

@Test func mbrWithPersistenceEndsWithALinuxPartition() throws {
    let total = 64 * gib / 512
    let layout = try PartitionLayout.make(scheme: .mbr, sectorSize: 512, totalSectors: total, name: "UBUNTU",
                                          persistenceBytes: 4 * gib)
    #expect(layout.startLBA == 2048)
    #expect(layout.persistenceStartLBA == total - 4 * gib / 512)
    #expect(layout.persistenceSectorCount == 4 * gib / 512)
    #expect(layout.sectorCount == layout.persistenceStartLBA - 2048)
    let mbr = layout.writes()[0].bytes
    #expect(mbr[446] == 0x80 && mbr[446 + 4] == 0x0C)
    #expect(mbr[462] == 0 && mbr[462 + 4] == 0x83)
    #expect(UInt64(mbr.le32(462 + 8)) == layout.persistenceStartLBA)
    #expect(UInt64(mbr.le32(462 + 12)) == layout.persistenceSectorCount)
    #expect(mbr[478..<510].allSatisfy { $0 == 0 })
}

@Test func exfatMainPartitionUsesType07AndBasicData() throws {
    let mbr = try PartitionLayout.make(scheme: .mbr, sectorSize: 512, totalSectors: 1 << 21, name: "DATA",
                                       fileSystem: .exfat).writes()[0].bytes
    #expect(mbr[446 + 4] == 0x07)
    let gpt = try PartitionLayout.make(scheme: .gpt, sectorSize: 512, totalSectors: 1 << 21, name: "DATA",
                                       fileSystem: .exfat).writes()[2].bytes
    #expect(Array(gpt[0..<16]) == PartitionLayout.guidBytes(PartitionLayout.basicDataType))
}

@Test(arguments: [512, 4096])
func gptWithPersistenceHasTwoEntries(sectorSize: Int) throws {
    let ss = UInt64(sectorSize)
    let total = 8 * gib / ss
    let layout = try PartitionLayout.make(scheme: .gpt, sectorSize: sectorSize, totalSectors: total, name: "DEBIAN",
                                          persistenceBytes: gib)
    let align = (1 << 20) / ss
    let entrySectors = 16_384 / ss
    let end = (total - 1 - entrySectors) / align * align
    #expect(layout.persistenceStartLBA == end - gib / ss)
    #expect(layout.persistenceSectorCount == gib / ss)
    #expect(layout.startLBA + layout.sectorCount == layout.persistenceStartLBA)
    let entries = layout.writes()[2].bytes
    #expect(Array(entries[128..<144]) == PartitionLayout.guidBytes(PartitionLayout.linuxDataType))
    #expect(entries.le64(128 + 32) == layout.persistenceStartLBA)
    #expect(entries.le64(128 + 40) == end - 1)
    #expect(String(decoding: (0..<17).map { entries.le16(128 + 56 + 2 * $0) }, as: UTF16.self) == "Linux Persistence")
    #expect(entries[256..<384].allSatisfy { $0 == 0 })
    let primary = layout.writes()[1].bytes
    #expect(primary.le32(88) == PartitionLayout.crc32(entries))
}

@Test func persistenceMustLeaveRoomForTheMainPartition() {
    #expect(throws: PartitionError.driveTooSmall) {
        try PartitionLayout.make(scheme: .mbr, sectorSize: 512, totalSectors: 8 * gib / 512, name: "X",
                                 persistenceBytes: 8 * gib)
    }
}

@Test func fdiskReadsTwoPartitions() throws {
    let dir = try TestDir()
    let path = dir.path("disk.img")
    let total: UInt64 = 409_600
    FileManager.default.createFile(atPath: path, contents: nil)
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    try handle.truncate(atOffset: total * 512)
    for w in try PartitionLayout.make(scheme: .mbr, sectorSize: 512, totalSectors: total, name: "X",
                                      persistenceBytes: 64 << 20).writes() {
        try handle.seek(toOffset: w.offset)
        try handle.write(contentsOf: Data(w.bytes))
    }
    try handle.close()
    let out = try run("/usr/sbin/fdisk", [path])
    #expect(out.contains("*1: 0C"))
    #expect(out.contains("[      2048 -     276480]"))
    #expect(out.contains(" 2: 83"))
    #expect(out.contains("[    278528 -     131072]"))
}
