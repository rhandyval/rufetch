import Foundation
import RufEtchCore

enum PrepareError: Error, CustomStringConvertible {
    case oneTargetOnly
    case invalidPlan(String)
    case partitionMismatch(String)
    case partitionMissing(String)

    var description: String {
        switch self {
        case .oneTargetOnly: return "Installers and formatting work on one drive at a time."
        case .invalidPlan(let message): return message
        case .partitionMismatch(let bsd):
            return "\(bsd): the new partition is not where it should be. Unplug the drive, plug it in again and retry."
        case .partitionMissing(let bsd):
            return "\(bsd): macOS did not pick up the new partition. Unplug the drive, plug it in again and retry."
        }
    }
}

/// Partitions a drive and gives it empty file systems in one pass: FAT32 (RufEtch's own formatter, with
/// ms-sys BIOS code when asked) or exFAT, and optionally an ext4 persistence partition. exFAT and ext4
/// are made beforehand in private sparse files and copied by their data extents. macOS re-reads the
/// partition table only when the drive is closed, so it never sees an unformatted partition.
struct DrivePreparer {
    static let partitionTimeout: TimeInterval = 20
    static let zeroChunk = 4 << 20

    let report: (ProgressSnapshot) -> Void
    let isCancelled: () -> Bool
    /// Re-verifies the target drive's identity; BSD numbers are reused, so a swapped drive could
    /// otherwise get its partition formatted.
    let recheck: () throws -> Void
    /// The bundled mke2fs, next to the helper.
    let mke2fs: String
    /// Keeps DiskArbitration away from the temporary image newfs_exfat formats.
    let blockMounts: (String) -> Void

    /// A sparse file system with its data extents, checked before the drive is touched.
    private struct CheckedVolume {
        let volume: SparseVolume
        let extents: [Range<UInt64>]

        init(_ volume: SparseVolume) throws {
            self.volume = volume
            extents = try volume.checkedExtents()
        }
    }

    private enum MainVolume {
        case fat32(FAT32Formatter)
        case sparse(CheckedVolume)
    }

    /// Returns the BSD name of the main partition, e.g. "disk4s1".
    func prepare(_ drive: DriveInfo, plan: DrivePlan) throws -> String {
        let label = plan.fileSystem == .fat32 ? FAT32.label(from: plan.label) : ExFAT.label(from: plan.label)
        let sectorSize = drive.blockSize
        let ss = UInt64(sectorSize)
        let layout = try PartitionLayout.make(
            scheme: plan.scheme, sectorSize: sectorSize, totalSectors: drive.size / ss, name: label,
            fileSystem: plan.fileSystem, persistenceBytes: plan.persistence?.bytes ?? 0,
            bootCode: plan.biosBootable ? BootCode.mbr : nil)
        // Built before the drive is touched: a failing tool leaves the drive as it was.
        let scratch = try PrivateDirectory(prefix: "rufetch-format")
        defer { withExtendedLifetime(scratch) {} }   // holds the sparse files until they are written
        let main: MainVolume
        switch plan.fileSystem {
        case .fat32:
            var fileSystem = try FAT32Formatter(bytesPerSector: sectorSize, totalSectors: layout.sectorCount,
                                                hiddenSectors: layout.startLBA, label: label)
            if plan.biosBootable { try fileSystem.installBIOSBootRecord() }
            main = .fat32(fileSystem)
        case .exfat:
            preparing("Preparing the exFAT file system")
            main = .sparse(try CheckedVolume(SparseVolume.exFAT(size: layout.sectorCount * ss, sectorSize: sectorSize,
                                                                label: label, in: scratch.url, onAttach: blockMounts)))
        }
        var persistence: CheckedVolume?
        if let persistencePlan = plan.persistence {
            if isCancelled() { throw FlashError.cancelled }
            preparing("Preparing the \(persistencePlan.label) persistence file system")
            persistence = try CheckedVolume(SparseVolume.ext4(
                size: layout.persistenceSectorCount * ss, label: persistencePlan.label,
                rootFiles: persistencePlan.rootFiles, mke2fs: mke2fs, in: scratch.url))
        }
        if isCancelled() { throw FlashError.cancelled }
        try recheck()

        try write(layout, main, persistence, to: drive, label: label)   // closing the drive makes macOS re-read it
        let partition = drive.bsdName + "s1"
        try waitForDevice(partition)
        try verifyGeometry(partition, start: layout.startLBA, count: layout.sectorCount, sectorSize: sectorSize)
        if layout.persistenceSectorCount > 0 {
            let second = drive.bsdName + "s2"
            try waitForDevice(second)
            try verifyGeometry(second, start: layout.persistenceStartLBA, count: layout.persistenceSectorCount,
                               sectorSize: sectorSize)
        }
        return partition
    }

    /// Steps before the drive is opened; the app does not yet warn that the drive may be incomplete.
    private func preparing(_ detail: String) {
        report(ProgressSnapshot(phase: .preparing, bytesDone: 0, bytesTotal: nil, fraction: 0,
                                bytesPerSecond: 0, secondsRemaining: nil, detail: detail))
    }

    private func step(_ detail: String) {
        report(ProgressSnapshot(phase: .formatting, bytesDone: 0, bytesTotal: nil, fraction: 0,
                                bytesPerSecond: 0, secondsRemaining: nil, detail: detail))
    }

    /// Clears old tables and file system signatures (first 2 MiB, last 1 MiB), writes the file systems
    /// where the partitions will be, and the partition table last.
    private func write(_ layout: PartitionLayout, _ main: MainVolume, _ persistence: CheckedVolume?,
                       to drive: DriveInfo, label: String) throws {
        let device = try FileBlockDevice(path: "/dev/r\(drive.bsdName)", name: drive.bsdName)
        // Reported only once the drive is open: the app warns about an incomplete drive from here on.
        step("Formatting \(label) as \(layout.fileSystem.displayName)")
        let zeros = AlignedZeros(count: Self.zeroChunk)
        let mib: UInt64 = 1 << 20
        for offset in [0, mib, drive.size - mib] {
            try zeros.write(to: device, at: offset, length: mib)
        }
        let ss = UInt64(layout.sectorSize)
        let partitionStart = layout.startLBA * ss
        switch main {
        case .fat32(let fileSystem):
            for region in fileSystem.writes() {
                if isCancelled() { throw FlashError.cancelled }
                try writeAligned(region.prefix, to: device, at: partitionStart + region.offset)
                let rest = region.length - UInt64(region.prefix.count)
                try zeros.write(to: device, at: partitionStart + region.offset + UInt64(region.prefix.count), length: rest)
            }
        case .sparse(let main):
            try main.volume.write(main.extents, to: device, at: partitionStart, isCancelled: isCancelled)
        }
        if let persistence {
            step("Writing the persistence file system")
            try persistence.volume.write(persistence.extents, to: device, at: layout.persistenceStartLBA * ss,
                                         isCancelled: isCancelled)
        }
        step("Writing the partition table")
        for write in layout.writes() {
            try writeAligned(write.bytes, to: device, at: write.offset)
        }
        try device.synchronize()
    }

    private func waitForDevice(_ bsdName: String) throws {
        let deadline = Date().addingTimeInterval(Self.partitionTimeout)
        while access("/dev/\(bsdName)", F_OK) != 0 {
            if isCancelled() { throw FlashError.cancelled }
            try recheck()
            guard Date() < deadline else { throw PrepareError.partitionMissing(bsdName) }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    /// The node must be the partition we just wrote: same size and offset as the layout.
    private func verifyGeometry(_ partition: String, start: UInt64, count: UInt64, sectorSize: Int) throws {
        let fd = open("/dev/r\(partition)", O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw PrepareError.partitionMissing(partition) }
        defer { close(fd) }
        var blocks: UInt64 = 0, base: UInt64 = 0
        let getBlockCount: UInt = 0x4008_6419   // DKIOCGETBLOCKCOUNT
        let getBase: UInt = 0x4008_6449         // DKIOCGETBASE
        guard ioctl(fd, getBlockCount, &blocks) == 0, ioctl(fd, getBase, &base) == 0,
              blocks == count, base == start * UInt64(sectorSize) else {
            throw PrepareError.partitionMismatch(partition)
        }
    }
}

/// A page-aligned buffer of zeros, written repeatedly to clear large ranges.
private final class AlignedZeros {
    private let buffer: UnsafeMutableRawBufferPointer

    init(count: Int) {
        buffer = .allocate(byteCount: count, alignment: 4096)
        buffer.initializeMemory(as: UInt8.self, repeating: 0)
    }

    deinit { buffer.deallocate() }

    func write(to device: BlockDevice, at offset: UInt64, length: UInt64) throws {
        var done: UInt64 = 0
        while done < length {
            let n = Int(min(UInt64(buffer.count), length - done))
            try device.write(UnsafeRawBufferPointer(rebasing: buffer[0..<n]), at: offset + done)
            done += UInt64(n)
        }
    }
}

/// Raw-device I/O goes through page-aligned buffers.
private func writeAligned(_ bytes: [UInt8], to device: BlockDevice, at offset: UInt64) throws {
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bytes.count, alignment: 4096)
    defer { buffer.deallocate() }
    buffer.copyBytes(from: bytes)
    try device.write(UnsafeRawBufferPointer(buffer), at: offset)
}
