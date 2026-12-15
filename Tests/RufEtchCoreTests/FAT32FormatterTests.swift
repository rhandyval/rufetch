import Foundation
import Testing
@testable import RufEtchCore

private let gib: UInt64 = 1 << 30

@Test func formatsAStickLikeWindows() throws {
    // The SanDisk Cruzer Blade: 61.5 GB, partition from LBA 2048 to the end.
    let total: UInt64 = 120_164_352 - 2048
    let fs = try FAT32Formatter(bytesPerSector: 512, totalSectors: total, hiddenSectors: 2048, label: "CCCOMA_X64F",
                                volumeID: 0x1234_5678)
    #expect(fs.sectorsPerCluster == 64)   // 32 KiB clusters above 32 GB
    let boot = fs.reservedArea
    #expect(Array(boot[0..<3]) == [0xEB, 0x58, 0x90])
    #expect(boot.le16(0x0B) == 512 && boot[0x0D] == 64 && boot.le16(0x0E) == 32 && boot[0x10] == 2)
    #expect(boot[0x15] == 0xF8 && boot.le32(0x1C) == 2048 && UInt64(boot.le32(0x20)) == total)
    #expect(UInt64(boot.le32(0x24)) == fs.sectorsPerFAT)
    #expect(boot.le32(0x2C) == 2 && boot.le16(0x30) == 1 && boot.le16(0x32) == 6)
    #expect(boot[0x40] == 0x80 && boot[0x42] == 0x29 && boot.le32(0x43) == 0x1234_5678)
    #expect(String(decoding: boot[0x47..<0x52], as: UTF8.self) == "CCCOMA_X64F")
    #expect(String(decoding: boot[0x52..<0x5A], as: UTF8.self) == "FAT32   ")
    #expect(boot[510] == 0x55 && boot[511] == 0xAA)
    // FSInfo
    #expect(boot.le32(512) == 0x4161_5252 && boot.le32(512 + 484) == 0x6141_7272)
    #expect(UInt64(boot.le32(512 + 488)) == fs.clusterCount - 1)
    #expect(boot.le32(512 + 492) == 3 && boot.le32(512 + 508) == 0xAA55_0000)
    // Backups at sector 6
    #expect(Array(boot[(6 * 512)..<(9 * 512)]) == Array(boot[0..<(3 * 512)]))
    // The FATs cover every cluster.
    #expect(fs.sectorsPerFAT * 512 / 4 >= fs.clusterCount + 2)
    #expect(fs.clusterCount == (total - 32 - 2 * fs.sectorsPerFAT) / 64)
}

@Test func writesCoverReservedAreaFatsAndRoot() throws {
    let fs = try FAT32Formatter(bytesPerSector: 512, totalSectors: 2_000_000, hiddenSectors: 2048, label: "RFTEST")
    let writes = fs.writes()
    #expect(writes.count == 4)
    #expect(writes[0].offset == 0 && writes[0].length == 32 * 512)
    #expect(writes[1].offset == 32 * 512 && writes[1].length == fs.sectorsPerFAT * 512)
    #expect(writes[2].offset == (32 + fs.sectorsPerFAT) * 512)
    #expect(Array(writes[1].prefix[0..<12]) == [0xF8, 0xFF, 0xFF, 0x0F, 0xFF, 0xFF, 0xFF, 0x0F, 0xFF, 0xFF, 0xFF, 0x0F])
    #expect(writes[3].offset == (32 + 2 * fs.sectorsPerFAT) * 512)
    #expect(writes[3].length == UInt64(fs.sectorsPerCluster) * 512)
    #expect(String(decoding: writes[3].prefix[0..<11], as: UTF8.self) == "RFTEST     ")
    #expect(writes[3].prefix[11] == 0x08)
    for write in writes {
        #expect(write.prefix.count % 512 == 0 && write.length % 512 == 0 && write.offset % 512 == 0)
    }
}

@Test func clusterSizesFollowWindows() throws {
    func spc(_ bytes: UInt64, _ bps: Int = 512) throws -> Int {
        try FAT32Formatter(bytesPerSector: bps, totalSectors: bytes / UInt64(bps), hiddenSectors: 2048, label: "X").sectorsPerCluster
    }
    #expect(try spc(200 << 20) == 1)
    #expect(try spc(4 * gib) == 8)
    #expect(try spc(12 * gib) == 16)
    #expect(try spc(30 * gib) == 32)
    #expect(try spc(64 * gib) == 64)
    #expect(try spc(64 * gib, 4096) == 8)   // 32 KiB clusters of 4 KiB sectors
}

@Test func refusesWhatFat32CannotHold() {
    #expect(throws: FAT32FormatError.tooSmall) {
        try FAT32Formatter(bytesPerSector: 512, totalSectors: 40_000, hiddenSectors: 2048, label: "X")
    }
    #expect(throws: FAT32FormatError.unsupportedSectorSize(520)) {
        try FAT32Formatter(bytesPerSector: 520, totalSectors: 4_000_000, hiddenSectors: 2048, label: "X")
    }
}

@Test func refusesMoreSectorsThanTotSec32Holds() throws {
    // 2^32 + 4096 sectors of 512 bytes would fit the cluster limit but not BPB_TotSec32.
    #expect(throws: FAT32FormatError.tooLarge) {
        try FAT32Formatter(bytesPerSector: 512, totalSectors: (1 << 32) + 4096, hiddenSectors: 2048, label: "X")
    }
    let fs = try FAT32Formatter(bytesPerSector: 512, totalSectors: UInt64(UInt32.max), hiddenSectors: 2048, label: "X")
    #expect(fs.reservedArea.le32(0x20) == UInt32.max)
}

@Test func biosBootRecordFitsTheFormatter() throws {
    var fs = try FAT32Formatter(bytesPerSector: 512, totalSectors: 2_000_000, hiddenSectors: 2048, label: "RFTEST")
    let freeCount = fs.reservedArea.le32(512 + 488)
    try fs.installBIOSBootRecord()
    #expect(Array(fs.reservedArea[0..<11]) == BootCode.fat32Jump)
    #expect(Array(fs.reservedArea[0x1800..<0x1A00]) == BootCode.fat32PE0x1800)
    #expect(fs.reservedArea.le32(512 + 488) == freeCount)
    #expect(String(decoding: fs.reservedArea[0x47..<0x52], as: UTF8.self) == "RFTEST     ")
}
