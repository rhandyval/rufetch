import Foundation

public enum FAT32FormatError: Error, Equatable, CustomStringConvertible {
    case tooSmall
    case tooLarge
    case unsupportedSectorSize(Int)

    public var description: String {
        switch self {
        case .tooSmall: return "The partition is too small for FAT32."
        case .tooLarge: return "The partition is too large for FAT32."
        case .unsupportedSectorSize(let size): return "Unsupported sector size (\(size) bytes) for FAT32."
        }
    }
}

/// A run of bytes to write, relative to the start of the partition: `prefix`, then zeros up to `length`.
public struct ZeroFilledWrite: Equatable, Sendable {
    public var offset: UInt64
    public var length: UInt64
    public var prefix: [UInt8]
}

/// An empty FAT32 file system, laid out as Microsoft's FAT specification (fatgen103) and Windows'
/// format do. The helper writes it in the same pass as the partition table, so macOS never sees the
/// new partition unformatted (which makes it show "The disk you attached was not readable").
public struct FAT32Formatter: Equatable, Sendable {
    public static let reservedSectors = 32
    public static let fatCount = 2
    static let backupBootSector = 6
    static let minClusters: UInt64 = 65_525
    static let maxClusters: UInt64 = 0x0FFF_FFF5

    public let bytesPerSector: Int
    public let totalSectors: UInt64
    public let sectorsPerCluster: Int
    public let sectorsPerFAT: UInt64
    public let clusterCount: UInt64
    /// Boot sectors, FSInfo and their backups: the whole reserved area.
    public private(set) var reservedArea: [UInt8]
    let label: String

    public init(bytesPerSector: Int, totalSectors: UInt64, hiddenSectors: UInt64, label: String,
                volumeID: UInt32 = .random(in: 0...UInt32.max)) throws {
        guard [512, 1024, 2048, 4096].contains(bytesPerSector) else {
            throw FAT32FormatError.unsupportedSectorSize(bytesPerSector)
        }
        // BPB_TotSec32 is the only sector count FAT32 has; more would be written truncated.
        guard totalSectors <= UInt64(UInt32.max) else { throw FAT32FormatError.tooLarge }
        let bps = UInt64(bytesPerSector)
        let spc = Int(max(1, Self.clusterBytes(forVolumeBytes: totalSectors * bps) / bps))
        let reserved = UInt64(Self.reservedSectors)
        guard totalSectors > reserved + 2 else { throw FAT32FormatError.tooSmall }
        // fatgen103: FATSz = ceil((size - reserved) / (entriesPerSector * spc + fats / 2)), with 4-byte entries.
        let divisor = (bps / 4) * UInt64(spc) + UInt64(Self.fatCount) / 2
        var fatSectors = (totalSectors - reserved + divisor - 1) / divisor
        var clusters = (totalSectors - reserved - UInt64(Self.fatCount) * fatSectors) / UInt64(spc)
        while fatSectors * bps / 4 < clusters + 2 {   // never smaller than the clusters need
            fatSectors += 1
            clusters = (totalSectors - reserved - UInt64(Self.fatCount) * fatSectors) / UInt64(spc)
        }
        guard clusters >= Self.minClusters else { throw FAT32FormatError.tooSmall }
        guard clusters <= Self.maxClusters else { throw FAT32FormatError.tooLarge }

        self.bytesPerSector = bytesPerSector
        self.totalSectors = totalSectors
        self.sectorsPerCluster = spc
        self.sectorsPerFAT = fatSectors
        self.clusterCount = clusters
        self.label = label
        reservedArea = Self.reservedArea(bps: bytesPerSector, spc: spc, totalSectors: totalSectors,
                                         hiddenSectors: hiddenSectors, fatSectors: fatSectors,
                                         clusters: clusters, label: label, volumeID: volumeID)
    }

    /// Cluster size Windows picks for FAT32 (fatgen103's table, in bytes).
    static func clusterBytes(forVolumeBytes size: UInt64) -> UInt64 {
        switch size {
        case ...(260 << 20): return 512
        case ...(8 << 30): return 4096
        case ...(16 << 30): return 8192
        case ...(32 << 30): return 16384
        default: return 32768
        }
    }

    /// Installs ms-sys' BIOS boot code (loads BOOTMGR) into the boot sectors.
    public mutating func installBIOSBootRecord() throws {
        try BootCode.installFAT32BootRecord(into: &reservedArea)
    }

    /// Everything to write, relative to the partition start: the reserved area, both FATs (empty
    /// apart from their first entries) and the root directory cluster holding the volume label.
    public func writes() -> [ZeroFilledWrite] {
        let bps = UInt64(bytesPerSector)
        var fatStart = [UInt8](repeating: 0, count: bytesPerSector)
        fatStart.putLE32(0x0FFF_FFF8, at: 0)   // media descriptor
        fatStart.putLE32(0x0FFF_FFFF, at: 4)   // end-of-chain marker / clean-shutdown bits
        fatStart.putLE32(0x0FFF_FFFF, at: 8)   // root directory: one cluster, end of chain
        var writes = [ZeroFilledWrite(offset: 0, length: UInt64(reservedArea.count), prefix: reservedArea)]
        for fat in 0..<Self.fatCount {
            let offset = (UInt64(Self.reservedSectors) + UInt64(fat) * sectorsPerFAT) * bps
            writes.append(ZeroFilledWrite(offset: offset, length: sectorsPerFAT * bps, prefix: fatStart))
        }
        var root = [UInt8](repeating: 0x20, count: 11)
        for (i, byte) in label.utf8.prefix(11).enumerated() { root[i] = byte }
        root.append(0x08)   // ATTR_VOLUME_ID
        root += [UInt8](repeating: 0, count: bytesPerSector - root.count)   // raw devices take whole sectors
        let rootOffset = (UInt64(Self.reservedSectors) + UInt64(Self.fatCount) * sectorsPerFAT) * bps
        writes.append(ZeroFilledWrite(offset: rootOffset, length: UInt64(sectorsPerCluster) * bps, prefix: root))
        return writes
    }

    private static func reservedArea(bps: Int, spc: Int, totalSectors: UInt64, hiddenSectors: UInt64,
                                     fatSectors: UInt64, clusters: UInt64, label: String,
                                     volumeID: UInt32) -> [UInt8] {
        var area = [UInt8](repeating: 0, count: reservedSectors * bps)
        // Boot sector with the FAT32 BIOS parameter block.
        area.replaceSubrange(0..<3, with: [0xEB, 0x58, 0x90])
        area.replaceSubrange(3..<11, with: Array("MSWIN4.1".utf8))
        area.putLE16(UInt16(bps), at: 0x0B)
        area[0x0D] = UInt8(spc)
        area.putLE16(UInt16(reservedSectors), at: 0x0E)
        area[0x10] = UInt8(fatCount)
        area[0x15] = 0xF8                                  // fixed media
        area.putLE16(63, at: 0x18)                         // sectors per track
        area.putLE16(255, at: 0x1A)                        // heads
        area.putLE32(UInt32(truncatingIfNeeded: hiddenSectors), at: 0x1C)
        area.putLE32(UInt32(truncatingIfNeeded: totalSectors), at: 0x20)
        area.putLE32(UInt32(truncatingIfNeeded: fatSectors), at: 0x24)
        area.putLE32(2, at: 0x2C)                          // root directory cluster
        area.putLE16(1, at: 0x30)                          // FSInfo sector
        area.putLE16(UInt16(backupBootSector), at: 0x32)
        area[0x40] = 0x80                                  // BIOS drive number
        area[0x42] = 0x29                                  // extended boot signature
        area.putLE32(volumeID, at: 0x43)
        var name = [UInt8](repeating: 0x20, count: 11)
        for (i, byte) in label.utf8.prefix(11).enumerated() { name[i] = byte }
        area.replaceSubrange(0x47..<0x52, with: name)
        area.replaceSubrange(0x52..<0x5A, with: Array("FAT32   ".utf8))
        area[510] = 0x55
        area[511] = 0xAA
        // FSInfo: free clusters (all but the root directory's) and where to look for the next one.
        let info = bps
        area.putLE32(0x4161_5252, at: info)
        area.putLE32(0x6141_7272, at: info + 484)
        area.putLE32(UInt32(truncatingIfNeeded: clusters - 1), at: info + 488)
        area.putLE32(3, at: info + 492)
        area.putLE32(0xAA55_0000, at: info + 508)
        // The third boot sector carries only a signature; ms-sys BIOS code fills it when installed.
        area[2 * bps + 510] = 0x55
        area[2 * bps + 511] = 0xAA
        // Backups of all three at sector 6, as Windows writes them.
        let backup = backupBootSector * bps
        area.replaceSubrange(backup..<(backup + 3 * bps), with: Array(area[0..<(3 * bps)]))
        return area
    }
}
