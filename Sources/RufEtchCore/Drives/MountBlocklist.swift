import Foundation

/// Disks the helper keeps macOS from mounting while it writes: everything on the target
/// devices, including the volumes of APFS containers synthesized from them (those have other
/// BSD names but share the target's `DADevicePath`).
public struct MountBlocklist: Equatable, Sendable {
    public var devicePaths: Set<String>
    public var wholeDisks: Set<String>

    public init(targets: [DriveIdentity] = []) {
        devicePaths = Set(targets.map { $0.devicePath.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        wholeDisks = Set(targets.map(\.bsdName))
    }

    /// Also blocks this disk (the temporary image the helper formats as exFAT).
    public mutating func add(wholeDisk bsdName: String) {
        wholeDisks.insert(SystemDisks.wholeDisk(of: bsdName))
    }

    public var isEmpty: Bool { devicePaths.isEmpty && wholeDisks.isEmpty }

    /// `description` is a `DADiskCopyDescription` dictionary of the disk about to be mounted.
    public func blocks(_ description: [String: Any]) -> Bool {
        if let path = (description["DADevicePath"] as? String)?.trimmingCharacters(in: .whitespaces),
           !path.isEmpty, devicePaths.contains(path) { return true }
        if let bsd = description["DAMediaBSDName"] as? String, wholeDisks.contains(SystemDisks.wholeDisk(of: bsd)) {
            return true
        }
        return false
    }
}
