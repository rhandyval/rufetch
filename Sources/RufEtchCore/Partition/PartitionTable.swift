import CZlib
import Foundation

/// Bytes to put on a drive at an offset.
public struct DiskWrite: Equatable, Sendable {
    public var offset: UInt64
    public var bytes: [UInt8]
}

public enum PartitionError: Error, Equatable, CustomStringConvertible {
    case driveTooSmall
    case driveTooLargeForMBR
    case biosBootNeedsMBR
    case biosBootNeeds512ByteSectors
    case unsupportedSectorSize(Int)

    public var description: String {
        switch self {
        case .driveTooSmall: return "The drive is too small."
        case .driveTooLargeForMBR: return "MBR cannot address more than 2³² sectors (2 TiB with 512-byte sectors). Choose GPT."
        case .biosBootNeedsMBR: return "BIOS boot needs the MBR partition scheme."
        case .biosBootNeeds512ByteSectors: return "BIOS boot needs a drive with 512-byte sectors. Choose GPT (UEFI)."
        case .unsupportedSectorSize(let size): return "Unsupported sector size (\(size) bytes)."
        }
    }
}

/// A partition table with one data partition that starts at 1 MiB, optionally followed by a Linux
/// persistence partition that ends at the end of the drive.
public struct PartitionLayout: Equatable, Sendable {
    public static let alignment: UInt64 = 1 << 20
    static let basicDataType = UUID(uuidString: "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7")!
    static let linuxDataType = UUID(uuidString: "0FC63DAF-8483-4772-8E79-3D69D8477DE4")!
    static let gptEntryCount = 128
    static let gptEntrySize = 128
    /// FAT32 with LBA addressing.
    static let fat32Type: UInt8 = 0x0C
    /// exFAT (shared with NTFS).
    static let exfatType: UInt8 = 0x07
    static let linuxType: UInt8 = 0x83
    /// Rufus' name for the partition.
    static let persistenceName = "Linux Persistence"

    public private(set) var scheme: PartitionScheme
    public private(set) var sectorSize: Int
    public private(set) var totalSectors: UInt64
    public private(set) var startLBA: UInt64
    public private(set) var sectorCount: UInt64
    public private(set) var fileSystem: VolumeFormat
    /// Zero when there is no persistence partition.
    public private(set) var persistenceStartLBA: UInt64
    public private(set) var persistenceSectorCount: UInt64
    /// The first 440 bytes of the MBR; nil leaves them zero.
    public private(set) var bootCode: [UInt8]?
    public private(set) var diskSignature: UInt32
    public private(set) var diskGUID: UUID
    public private(set) var partitionGUID: UUID
    public private(set) var persistenceGUID: UUID
    public private(set) var partitionName: String

    public static func make(scheme: PartitionScheme, sectorSize: Int, totalSectors: UInt64, name: String,
                            fileSystem: VolumeFormat = .fat32, persistenceBytes: UInt64 = 0, bootCode: [UInt8]? = nil,
                            diskSignature: UInt32 = .random(in: 1...UInt32.max), diskGUID: UUID = UUID(),
                            partitionGUID: UUID = UUID(), persistenceGUID: UUID = UUID()) throws -> PartitionLayout {
        guard [512, 1024, 2048, 4096].contains(sectorSize) else { throw PartitionError.unsupportedSectorSize(sectorSize) }
        if let bootCode {
            precondition(bootCode.count == 440, "MBR boot code is 440 bytes")
            guard scheme == .mbr else { throw PartitionError.biosBootNeedsMBR }
            guard sectorSize == 512 else { throw PartitionError.biosBootNeeds512ByteSectors }
        }
        let ss = UInt64(sectorSize)
        let align = alignment / ss
        let entrySectors = UInt64(gptEntryCount * gptEntrySize) / ss
        let end: UInt64   // exclusive
        switch scheme {
        case .mbr:
            guard totalSectors <= UInt64(UInt32.max) else { throw PartitionError.driveTooLargeForMBR }
            end = totalSectors
        case .gpt:
            guard totalSectors > 2 * entrySectors + 2 else { throw PartitionError.driveTooSmall }
            let lastUsable = totalSectors - 2 - entrySectors
            end = (lastUsable + 1) / align * align
        }
        var mainEnd = end
        var persistenceStart: UInt64 = 0
        var persistenceCount: UInt64 = 0
        if persistenceBytes > 0 {
            let wanted = persistenceBytes / ss / align * align
            guard wanted > 0, end > wanted else { throw PartitionError.driveTooSmall }
            persistenceStart = (end - wanted) / align * align
            persistenceCount = end - persistenceStart
            mainEnd = persistenceStart
        }
        guard mainEnd > 2 * align else { throw PartitionError.driveTooSmall }
        return PartitionLayout(scheme: scheme, sectorSize: sectorSize, totalSectors: totalSectors, startLBA: align,
                               sectorCount: mainEnd - align, fileSystem: fileSystem,
                               persistenceStartLBA: persistenceStart, persistenceSectorCount: persistenceCount,
                               bootCode: bootCode, diskSignature: scheme == .mbr ? diskSignature : 0, diskGUID: diskGUID,
                               partitionGUID: partitionGUID, persistenceGUID: persistenceGUID, partitionName: name)
    }

    public func writes() -> [DiskWrite] {
        switch scheme {
        case .mbr:
            var entries = Self.mbrEntry(bootable: true, type: fileSystem == .fat32 ? Self.fat32Type : Self.exfatType,
                                        start: startLBA, count: sectorCount)
            if persistenceSectorCount > 0 {
                entries += Self.mbrEntry(bootable: false, type: Self.linuxType, start: persistenceStartLBA,
                                         count: persistenceSectorCount)
            }
            return [DiskWrite(offset: 0, bytes: mbrSector(entries))]
        case .gpt:
            return gptWrites()
        }
    }

    private func mbrSector(_ entries: [UInt8]) -> [UInt8] {
        var sector = [UInt8](repeating: 0, count: sectorSize)
        if let bootCode { for (i, byte) in bootCode.enumerated() { sector[i] = byte } }
        sector.putLE32(diskSignature, at: 440)
        sector.replaceSubrange(446..<(446 + entries.count), with: entries)
        sector[510] = 0x55
        sector[511] = 0xAA
        return sector
    }

    private func gptWrites() -> [DiskWrite] {
        let ss = UInt64(sectorSize)
        let entrySectors = UInt64(Self.gptEntryCount * Self.gptEntrySize) / ss
        let lastLBA = totalSectors - 1
        var entries = [UInt8](repeating: 0, count: Self.gptEntryCount * Self.gptEntrySize)
        func put(type: UUID, guid: UUID, first: UInt64, count: UInt64, name: String, at base: Int) {
            entries.replaceSubrange(base..<(base + 16), with: Self.guidBytes(type))
            entries.replaceSubrange((base + 16)..<(base + 32), with: Self.guidBytes(guid))
            entries.putLE64(first, at: base + 32)
            entries.putLE64(first + count - 1, at: base + 40)
            for (i, unit) in name.utf16.prefix(36).enumerated() { entries.putLE16(unit, at: base + 56 + 2 * i) }
        }
        put(type: Self.basicDataType, guid: partitionGUID, first: startLBA, count: sectorCount, name: partitionName, at: 0)
        if persistenceSectorCount > 0 {
            put(type: Self.linuxDataType, guid: persistenceGUID, first: persistenceStartLBA, count: persistenceSectorCount,
                name: Self.persistenceName, at: Self.gptEntrySize)
        }
        let entriesCRC = Self.crc32(entries)

        func header(current: UInt64, backup: UInt64, entriesLBA: UInt64) -> [UInt8] {
            var h = [UInt8](repeating: 0, count: sectorSize)
            h.replaceSubrange(0..<8, with: Array("EFI PART".utf8))
            h.putLE32(0x0001_0000, at: 8)
            h.putLE32(92, at: 12)
            h.putLE64(current, at: 24)
            h.putLE64(backup, at: 32)
            h.putLE64(2 + entrySectors, at: 40)
            h.putLE64(totalSectors - 2 - entrySectors, at: 48)
            h.replaceSubrange(56..<72, with: Self.guidBytes(diskGUID))
            h.putLE64(entriesLBA, at: 72)
            h.putLE32(UInt32(Self.gptEntryCount), at: 80)
            h.putLE32(UInt32(Self.gptEntrySize), at: 84)
            h.putLE32(entriesCRC, at: 88)
            h.putLE32(Self.crc32(Array(h[0..<92])), at: 16)
            return h
        }

        let protective = Self.mbrEntry(bootable: false, type: 0xEE, start: 1, count: min(lastLBA, UInt64(UInt32.max)))
        return [
            DiskWrite(offset: 0, bytes: mbrSector(protective)),
            DiskWrite(offset: ss, bytes: header(current: 1, backup: lastLBA, entriesLBA: 2)),
            DiskWrite(offset: 2 * ss, bytes: entries),
            DiskWrite(offset: (lastLBA - entrySectors) * ss, bytes: entries),
            DiskWrite(offset: lastLBA * ss, bytes: header(current: lastLBA, backup: 1, entriesLBA: lastLBA - entrySectors)),
        ]
    }

    static func mbrEntry(bootable: Bool, type: UInt8, start: UInt64, count: UInt64) -> [UInt8] {
        var e = [UInt8](repeating: 0, count: 16)
        e[0] = bootable ? 0x80 : 0
        e.replaceSubrange(1..<4, with: chs(start))
        e[4] = type
        e.replaceSubrange(5..<8, with: chs(start + count - 1))
        e.putLE32(UInt32(truncatingIfNeeded: start), at: 8)
        e.putLE32(UInt32(min(count, UInt64(UInt32.max))), at: 12)
        return e
    }

    /// Cylinder-head-sector address for 255 heads and 63 sectors per track, capped like fdisk does.
    static func chs(_ lba: UInt64) -> [UInt8] {
        let sectorsPerTrack: UInt64 = 63, heads: UInt64 = 255
        let cylinder = lba / (sectorsPerTrack * heads)
        guard cylinder <= 1023 else { return [0xFE, 0xFF, 0xFF] }
        let head = (lba / sectorsPerTrack) % heads
        let sector = lba % sectorsPerTrack + 1
        return [UInt8(head), UInt8(sector | ((cylinder >> 2) & 0xC0)), UInt8(cylinder & 0xFF)]
    }

    /// GPT stores the first three GUID fields little-endian.
    static func guidBytes(_ uuid: UUID) -> [UInt8] {
        let u = uuid.uuid
        let b = [u.0, u.1, u.2, u.3, u.4, u.5, u.6, u.7, u.8, u.9, u.10, u.11, u.12, u.13, u.14, u.15]
        return [b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6]] + Array(b[8...])
    }

    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        UInt32(bytes.withUnsafeBufferPointer { CZlib.crc32(0, $0.baseAddress, uInt($0.count)) })
    }
}
