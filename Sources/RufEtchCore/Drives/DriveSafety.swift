import Foundation

public enum TargetVerdict: Equatable, Sendable {
    case ok
    /// Selectable, but bigger than the large-drive threshold: needs a second confirmation.
    case large
    case tooSmall
    case systemDisk
    /// An APFS container (or similar) synthesized on top of another drive's partition.
    case synthesized
    case internalDisk
    /// A fixed external disk (e.g. USB hard drive) while those are hidden.
    case notRemovable
    case virtualDisk
    case readOnly
    case sourceDrive

    public var isSelectable: Bool { self == .ok || self == .large }

    public var label: String {
        switch self {
        case .ok: return ""
        case .large: return "Large"
        case .tooSmall: return "Too small"
        case .systemDisk: return "System drive"
        case .synthesized: return "Container"
        case .internalDisk: return "Internal"
        case .notRemovable: return "Hard drive"
        case .virtualDisk: return "Disk image"
        case .readOnly: return "Read-only"
        case .sourceDrive: return "Source"
        }
    }
}

public struct SafetyPolicy: Equatable, Sendable {
    public var largeDriveThreshold: UInt64
    /// Rufus "List USB Hard Drives".
    public var allowFixedExternalDrives: Bool
    public var allowVirtualDrives: Bool

    public init(largeDriveThreshold: UInt64 = 128_000_000_000,
                allowFixedExternalDrives: Bool = false, allowVirtualDrives: Bool = false) {
        self.largeDriveThreshold = largeDriveThreshold
        self.allowFixedExternalDrives = allowFixedExternalDrives
        self.allowVirtualDrives = allowVirtualDrives
    }
}

public enum DriveSafety {
    /// Decides whether `drive` may be written. Order matters: the most serious
    /// reason wins so the UI shows it.
    public static func verdict(for drive: DriveInfo, imageSize: UInt64?, systemDisks: Set<String>,
                               sourceDisks: Set<String>, policy: SafetyPolicy) -> TargetVerdict {
        if systemDisks.contains(drive.bsdName) { return .systemDisk }
        if drive.isSynthesized { return .synthesized }
        // External disks are always removable or ejectable; one that is neither is
        // treated as internal even when DiskArbitration has no DADeviceInternal key.
        // The built-in SD card reader reports itself as internal; a removable card in it is fine.
        let isBuiltInCardReader = drive.isInternal && drive.isRemovable && drive.busProtocol == "Secure Digital"
        if (drive.isInternal && !isBuiltInCardReader) || (!drive.isVirtual && !drive.isRemovable && !drive.isEjectable) { return .internalDisk }
        if drive.isVirtual && !policy.allowVirtualDrives { return .virtualDisk }
        if sourceDisks.contains(drive.bsdName) { return .sourceDrive }
        if !drive.isWritable { return .readOnly }
        if !drive.isVirtual && !drive.isRemovable && !policy.allowFixedExternalDrives { return .notRemovable }
        if drive.size == 0 { return .tooSmall }
        if let imageSize, imageSize > drive.size { return .tooSmall }
        if drive.size > policy.largeDriveThreshold { return .large }
        return .ok
    }
}
