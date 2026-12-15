import Foundation

/// A whole physical (or virtual) disk as reported by DiskArbitration.
public struct DriveInfo: Identifiable, Equatable, Sendable {
    public var bsdName: String
    /// IORegistry path of the device; stable while the drive stays plugged in.
    public var devicePath: String
    /// Registry path of the media (`DAMediaPath`, untrimmed): device-tree plane when the media is in it, else service plane.
    public var mediaPath: String
    public var mediaName: String
    public var vendor: String
    public var model: String
    public var size: UInt64
    public var blockSize: Int
    public var isInternal: Bool
    public var isRemovable: Bool
    public var isEjectable: Bool
    public var isWritable: Bool
    /// "USB", "Secure Digital", "Thunderbolt", "Virtual Interface", ...
    public var busProtocol: String
    /// `DAAppearanceTime`: seconds since the drive appeared (0 if unknown); differs on every replug.
    public var appearanceTime: Double

    public var id: String { bsdName }
    public var isVirtual: Bool { busProtocol == "Virtual Interface" || model == "Disk Image" }

    /// A whole disk that macOS builds on top of a partition of another disk (an APFS container,
    /// CoreStorage or RAID volume). It shares the real drive's `devicePath`, but writing it would
    /// only overwrite that partition. A real drive's media hangs directly off its device's block
    /// storage driver. Only service-plane paths can be compared: DiskArbitration reports media
    /// in the device tree (e.g. the internal SSD) by their device-tree path, and synthesized
    /// media are never placed there.
    public var isSynthesized: Bool {
        guard !devicePath.isEmpty else { return false }
        if mediaContent == Self.apfsContainerGUID { return true }
        if mediaPath.isEmpty { return true }   // cannot prove it is a real drive: fail closed
        guard mediaPath.hasPrefix("IOService:") else { return false }
        return mediaPath != rawDevicePath + "/IOBlockStorageDriver/" + rawMediaName
    }

    static let apfsContainerGUID = "EF57347C-0000-11AA-AA11-00306543ECAC"
    /// `DAMediaContent`: partition-scheme / content GUID of the media.
    public var mediaContent: String
    // The untrimmed DiskArbitration strings, which the registry path is built from.
    private var rawDevicePath: String
    private var rawMediaName: String

    public var displayName: String {
        let name = [vendor, model].filter { !$0.isEmpty }.joined(separator: " ")
        return name.isEmpty ? mediaName : name
    }

    public var identity: DriveIdentity {
        DriveIdentity(bsdName: bsdName, devicePath: devicePath, mediaName: mediaName, size: size,
                      appearanceTime: appearanceTime)
    }

    /// Builds a drive from a `DADiskCopyDescription` dictionary. Returns nil for
    /// partitions and media without a BSD name.
    public init?(description d: [String: Any]) {
        guard (d["DAMediaWhole"] as? Bool) == true,
              let bsd = d["DAMediaBSDName"] as? String else { return nil }
        func text(_ key: String) -> String {
            ((d[key] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        }
        bsdName = bsd
        devicePath = text("DADevicePath")
        mediaPath = (d["DAMediaPath"] as? String) ?? ""
        mediaName = text("DAMediaName")
        mediaContent = text("DAMediaContent")
        rawDevicePath = (d["DADevicePath"] as? String) ?? ""
        rawMediaName = (d["DAMediaName"] as? String) ?? ""
        vendor = text("DADeviceVendor")
        model = text("DADeviceModel")
        size = (d["DAMediaSize"] as? NSNumber)?.uint64Value ?? 0
        blockSize = (d["DAMediaBlockSize"] as? NSNumber)?.intValue ?? 512
        isInternal = (d["DADeviceInternal"] as? Bool) ?? false
        isRemovable = (d["DAMediaRemovable"] as? Bool) ?? false
        isEjectable = (d["DAMediaEjectable"] as? Bool) ?? false
        isWritable = (d["DAMediaWritable"] as? Bool) ?? false
        busProtocol = text("DADeviceProtocol")
        appearanceTime = (d["DAAppearanceTime"] as? NSNumber)?.doubleValue ?? 0
    }
}
