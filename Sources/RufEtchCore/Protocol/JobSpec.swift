import Foundation

/// A target drive as it looked when the user selected it. The helper re-reads
/// the drive and refuses to write if any field changed (e.g. disk renumbering).
public struct DriveIdentity: Codable, Equatable, Hashable, Sendable {
    public var bsdName: String
    public var devicePath: String
    public var mediaName: String
    public var size: UInt64
    /// `DAAppearanceTime`: changes every time the drive is plugged in, so a swapped stick of the
    /// same model in the same port is caught too.
    public var appearanceTime: Double

    public init(bsdName: String, devicePath: String, mediaName: String, size: UInt64, appearanceTime: Double) {
        self.bsdName = bsdName
        self.devicePath = devicePath
        self.mediaName = mediaName
        self.size = size
        self.appearanceTime = appearanceTime
    }
}

public enum PartitionScheme: String, Codable, Sendable, CaseIterable {
    case mbr, gpt
}

/// File system of the drive's main partition.
public enum VolumeFormat: String, Codable, Sendable, CaseIterable {
    case fat32, exfat

    public var displayName: String { self == .fat32 ? "FAT32" : "exFAT" }
}

/// A Linux persistence partition after the main one: ext4, found at boot by its label.
public struct PersistencePlan: Codable, Equatable, Sendable {
    public enum Style: String, Codable, Sendable {
        /// Ubuntu and Mint: label "casper-rw", kernel option "persistent".
        case casper
        /// Debian and Kali: label "persistence", a persistence.conf with "/ union", kernel option "persistence".
        case liveBoot
    }

    /// Rufus' smallest ext partition (MIN_EXT_SIZE).
    public static let minimumBytes: UInt64 = 256 << 20

    public var style: Style
    public var bytes: UInt64

    public init(style: Style, bytes: UInt64) {
        self.style = style
        self.bytes = bytes
    }

    public var label: String { style == .casper ? "casper-rw" : "persistence" }
    public var kernelOption: String { style == .casper ? "persistent" : "persistence" }
    /// Files for the new file system's root. live-boot ignores the partition without the final LF.
    public var rootFiles: [String: Data] { style == .liveBoot ? ["persistence.conf": Data("/ union\n".utf8)] : [:] }
}

/// How the helper partitions and formats a drive before the app copies files onto it (or leaves it empty).
public struct DrivePlan: Codable, Equatable, Sendable {
    public var scheme: PartitionScheme
    /// Install BIOS boot code (MBR code and a FAT32 boot record that loads BOOTMGR). MBR and FAT32 only.
    public var biosBootable: Bool
    /// Volume label; the helper sanitises it again for the file system.
    public var label: String
    /// Bytes the drive must hold; smaller drives are refused.
    public var requiredBytes: UInt64
    public var fileSystem: VolumeFormat
    /// An ext4 partition after the main one, for Linux persistence.
    public var persistence: PersistencePlan?

    public init(scheme: PartitionScheme, biosBootable: Bool, label: String, requiredBytes: UInt64,
                fileSystem: VolumeFormat = .fat32, persistence: PersistencePlan? = nil) {
        self.scheme = scheme
        self.biosBootable = biosBootable
        self.label = label
        self.requiredBytes = requiredBytes
        self.fileSystem = fileSystem
        self.persistence = persistence
    }

    /// Why the helper must refuse this plan, or nil. Checked before any drive is unmounted.
    public func validationError() -> String? {
        if biosBootable && scheme != .mbr { return "BIOS boot needs an MBR partition table." }
        if biosBootable && fileSystem != .fat32 { return "BIOS boot needs FAT32." }
        if let persistence {
            if fileSystem != .fat32 { return "Persistence needs a FAT32 main partition." }
            if persistence.bytes < PersistencePlan.minimumBytes { return "The persistence partition must be at least 256 MB." }
        }
        return nil
    }
}

/// Everything the privileged helper needs to run one job.
public struct JobSpec: Codable, Equatable, Sendable {
    public enum Operation: Codable, Equatable, Sendable {
        case flashImage(path: String)
        /// Partition and format the single target for a Windows installer; the app copies the files.
        case prepareDrive(DrivePlan)
    }

    public var operation: Operation
    public var targets: [DriveIdentity]
    public var verify: Bool
    public var ejectOnSuccess: Bool
    /// Allows disk-image-backed devices as targets. Only integration tests set this.
    public var allowVirtualTargets: Bool

    public init(operation: Operation, targets: [DriveIdentity], verify: Bool,
                ejectOnSuccess: Bool, allowVirtualTargets: Bool) {
        self.operation = operation
        self.targets = targets
        self.verify = verify
        self.ejectOnSuccess = ejectOnSuccess
        self.allowVirtualTargets = allowVirtualTargets
    }
}
