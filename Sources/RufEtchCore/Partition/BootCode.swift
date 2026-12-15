public enum BootCodeError: Error, Equatable, CustomStringConvertible {
    case notFAT32
    case unsupportedSectorSize(Int)

    public var description: String {
        switch self {
        case .notFAT32: return "The new partition does not hold a FAT32 file system."
        case .unsupportedSectorSize(let size):
            return "BIOS boot needs 512-byte sectors; this drive uses \(size). Choose GPT (UEFI)."
        }
    }
}

/// BIOS boot code from ms-sys: the Windows 7 MBR, and the FAT32 boot record that loads BOOTMGR.
public enum BootCode {
    /// The partition's first 13 sectors: everything `installFAT32BootRecord` reads and rewrites.
    public static let fat32RegionLength = 0x1A00

    /// The first 440 bytes of the MBR.
    public static var mbr: [UInt8] { windows7MBR }

    /// ms-sys `write_fat_32_pe_br` with the label kept, except that the FSInfo free-cluster count and
    /// next-free hint (0x3E8..<0x3F0) written by `newfs_msdos` stay as they are (ms-sys' template
    /// would set the free count to 0). The boot code reads the drive number from the BPB (0x40) and ignores
    /// the BIOS' DL, so it is forced to 0x80 as Rufus does. The patched sectors 0–2 are mirrored to the backup boot
    /// sectors, as Windows' format does.
    public static func installFAT32BootRecord(into region: inout [UInt8]) throws {
        guard region.count >= fat32RegionLength else { throw BootCodeError.notFAT32 }
        guard Array(region[0x52..<0x5A]) == Array("FAT32   ".utf8), region[0x1FE] == 0x55, region[0x1FF] == 0xAA else {
            throw BootCodeError.notFAT32
        }
        let bytesPerSector = Int(region.le16(0x0B))
        guard bytesPerSector == 512 else { throw BootCodeError.unsupportedSectorSize(bytesPerSector) }
        // Sector 12 holds the second-stage code; FSInfo must be sector 1 where the template expects it.
        guard region.le16(0x0E) >= 13, region.le16(0x30) == 1 else { throw BootCodeError.notFAT32 }
        put(fat32Jump, at: 0, into: &region)
        put(Array(fat32PE0x52.prefix(0x3E8 - 0x52)), at: 0x52, into: &region)
        put(fat32PE0x3F0, at: 0x3F0, into: &region)
        put(fat32PE0x1800, at: 0x1800, into: &region)
        region[0x40] = 0x80
        let backup = Int(region.le16(0x32))
        if backup >= 3, (backup + 3) * 512 <= 0x1800 {
            region.replaceSubrange((backup * 512)..<((backup + 3) * 512), with: Array(region[0..<(3 * 512)]))
        }
    }

    private static func put(_ bytes: [UInt8], at offset: Int, into region: inout [UInt8]) {
        region.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
    }
}
