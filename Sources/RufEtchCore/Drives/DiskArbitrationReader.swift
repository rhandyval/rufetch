import DiskArbitration
import Foundation

/// One-off DiskArbitration lookups (no callbacks).
public enum DiskArbitrationReader {
    public static func description(bsdName: String) -> [String: Any]? {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName),
              let desc = DADiskCopyDescription(disk) else { return nil }
        return desc as? [String: Any]
    }

    public static func drive(bsdName: String) -> DriveInfo? {
        description(bsdName: bsdName).flatMap(DriveInfo.init(description:))
    }
}
