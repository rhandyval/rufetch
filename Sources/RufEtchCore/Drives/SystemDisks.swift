import Foundation

/// Whole-disk BSD names that back the running system ("/").
public enum SystemDisks {
    public enum Failure: Error { case badPlist
        case diskutilFailed(Int32)
        case timedOut
    }

    /// Lenient: whole disks named by `ParentWholeDisk` and `APFSPhysicalStores`; empty if none.
    public static func parse(infoPlist: Data) -> Set<String> {
        guard let dict = (try? PropertyListSerialization.propertyList(from: infoPlist, format: nil))
                as? [String: Any] else { return [] }
        var disks = Set<String>()
        if let parent = dict["ParentWholeDisk"] as? String { disks.insert(wholeDisk(of: parent)) }
        for store in dict["APFSPhysicalStores"] as? [[String: Any]] ?? [] {
            if let id = store["APFSPhysicalStore"] as? String { disks.insert(wholeDisk(of: id)) }
        }
        return disks
    }

    /// Parses `diskutil info -plist /`.
    public static func parse(rootInfoPlist: Data) throws -> Set<String> {
        guard (try PropertyListSerialization.propertyList(from: rootInfoPlist, format: nil)) is [String: Any] else {
            throw Failure.badPlist
        }
        let disks = parse(infoPlist: rootInfoPlist)
        guard !disks.isEmpty else { throw Failure.badPlist }
        return disks
    }

    static let diskutilTimeout: TimeInterval = 15

    /// Runs `diskutil info -plist <target>`; nil on failure, timeout or non-zero exit.
    private static func diskutilInfo(_ target: String) throws -> (status: Int32, data: Data)? {
        switch try Subprocess.run("/usr/sbin/diskutil", ["info", "-plist", target], timeout: diskutilTimeout) {
        case .exited(let status, let stdout, _): return (status, Data(stdout.utf8))
        case .timedOut: return nil
        }
    }

    /// Whole disks behind `bsdName`, following APFS volumes to their physical stores.
    /// Always includes the disk's own whole disk; on any error that is all it returns.
    public static func backingDisks(of bsdName: String) -> Set<String> {
        var disks: Set<String> = [wholeDisk(of: bsdName)]
        if let r = try? diskutilInfo("/dev/\(bsdName)"), r.status == 0 { disks.formUnion(parse(infoPlist: r.data)) }
        return disks
    }

    /// Whole disks behind the volume holding the file at `path`; empty on failure.
    public static func backingDisks(ofFileAt path: String) -> Set<String> {
        var st = stat()
        guard stat(path, &st) == 0 else { return [] }
        return backingDisks(ofDevice: st.st_dev)
    }

    /// Whole disks behind the volume holding the open file `fd`; empty on failure.
    public static func backingDisks(ofDescriptor fd: Int32) -> Set<String> {
        var st = stat()
        guard fstat(fd, &st) == 0 else { return [] }
        return backingDisks(ofDevice: st.st_dev)
    }

    private static func backingDisks(ofDevice dev: dev_t) -> Set<String> {
        guard let name = devname(dev, S_IFBLK) else { return [] }
        return backingDisks(of: String(cString: name))
    }

    /// "disk3s1s1" → "disk3".
    public static func wholeDisk(of bsdName: String) -> String {
        guard let r = bsdName.range(of: #"^disk\d+"#, options: .regularExpression) else { return bsdName }
        return String(bsdName[r])
    }

    public static func current() throws -> Set<String> {
        guard let r = try diskutilInfo("/") else { throw Failure.timedOut }
        guard r.status == 0 else { throw Failure.diskutilFailed(r.status) }
        return try parse(rootInfoPlist: r.data)
    }
}
