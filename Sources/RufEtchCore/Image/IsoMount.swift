import Foundation

public enum IsoMountError: Error, Equatable, CustomStringConvertible {
    case attachFailed(String)

    public var description: String {
        switch self {
        case .attachFailed(let detail): return "Could not open the ISO: \(detail)"
        }
    }
}

/// An ISO attached read-only with hdiutil and mounted at a private path hidden from Finder.
/// The app attaches it with the user's own permissions; the privileged helper never reads it.
/// Mounts of the same ISO share one attachment; only the process that attached it detaches it.
public final class IsoMount: @unchecked Sendable {
    public let root: URL
    /// Whole-disk device of the attached image, e.g. "/dev/disk7".
    public let device: String
    /// Registry key: device plus mount point, so a disk number macOS hands out again is not mistaken for an old attachment.
    private let key: String
    private let isoPath: String
    private var released = false

    /// What `statfs` says about a mounted volume.
    struct VolumeInfo: Equatable {
        var fsType: String
        var readOnly: Bool
        var ownerUID: UInt32
    }

    /// What `hdiutil info` says about an ISO we are about to open.
    enum Existing: Equatable {
        case notAttached
        /// Attached (by someone) but with no ISO 9660 or UDF file system mounted.
        case unreadable
        /// Attached writable, shadowed, read-write or by another user: its contents may differ from the ISO.
        case untrusted
        case mounted(device: String, mountPoint: URL)
    }

    /// Per attachment (see `key`): how many IsoMounts use it, and whether this process attached it.
    /// One lock covers the registry and the hdiutil calls so attach and detach cannot interleave.
    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: (users: Int, owned: Bool)] = [:]

    public init(isoPath: String) throws {
        Self.registryLock.lock()
        defer { Self.registryLock.unlock() }
        let (device, root, owned) = try Self.open(isoPath: isoPath)
        let key = "\(device) \(root.path)"
        let entry = Self.registry[key]
        Self.registry[key] = ((entry?.users ?? 0) + 1, entry?.owned ?? owned)
        self.key = key
        self.isoPath = isoPath
        self.device = device
        self.root = root
    }

    private static func open(isoPath: String) throws -> (device: String, root: URL, owned: Bool) {
        let info: Subprocess.Outcome
        do {
            info = try Subprocess.run("/usr/bin/hdiutil", ["info", "-plist"], timeout: 60)
        } catch {
            throw IsoMountError.attachFailed("could not run hdiutil: \(error)")
        }
        if case .exited(0, let stdout, _) = info {
            switch parse(infoPlist: Data(stdout.utf8), imagePath: isoPath) {
            case .mounted(let device, let mountPoint): return (device, mountPoint, false)
            case .unreadable:
                throw IsoMountError.attachFailed("it is open elsewhere without a readable file system; eject it and try again")
            case .untrusted:
                throw IsoMountError.attachFailed("it is already attached in a way RufEtch cannot trust (writable, shadowed or owned by another user); eject it and try again")
            case .notAttached: break
            }
        }
        var outcome: Subprocess.Outcome
        do {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("rufetch-iso", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let arguments = ["attach", "-plist", "-readonly", "-nobrowse", "-noverify", "-noautofsck",
                             "-mountrandom", base.path, isoPath]
            outcome = try Subprocess.run("/usr/bin/hdiutil", arguments, timeout: 120)
            // On a busy Mac hdiutil occasionally reports "no mountable file systems" for a good image.
            if case .exited(let status, _, _) = outcome, status != 0 {
                Thread.sleep(forTimeInterval: 1)
                outcome = try Subprocess.run("/usr/bin/hdiutil", arguments, timeout: 120)
            }
        } catch {
            throw IsoMountError.attachFailed("could not run hdiutil: \(error)")
        }
        switch outcome {
        case .exited(0, let stdout, _):
            let data = Data(stdout.utf8)
            guard let parsed = parse(attachPlist: data) else {
                // init is failing, so deinit will not run: detach here. A hybrid ISO mounts only its msdos slice.
                if let device = anyDevice(attachPlist: data) { forceDetach(device) }
                throw IsoMountError.attachFailed("no ISO 9660 or UDF file system")
            }
            return (parsed.device, parsed.mountPoint, true)
        case .exited(let status, let stdout, let stderr):
            let text = Subprocess.combined(stdout: stdout, stderr: stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            throw IsoMountError.attachFailed(text.isEmpty ? "hdiutil failed (\(status))" : text)
        case .timedOut:
            throw IsoMountError.attachFailed("hdiutil timed out")
        }
    }

    /// File system type, read-only flag and owner of the volume mounted at `path`.
    static func volumeInfo(_ path: String) -> VolumeInfo? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        let type = withUnsafeBytes(of: &fs.f_fstypename) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        return VolumeInfo(fsType: type, readOnly: fs.f_flags & UInt32(MNT_RDONLY) != 0, ownerUID: fs.f_owner)
    }

    private static func isoVolume(in entity: [String: Any], _ volume: (String) -> VolumeInfo?)
        -> (device: String, mountPoint: URL, info: VolumeInfo)? {
        guard let mountPoint = entity["mount-point"] as? String,
              let devEntry = entity["dev-entry"] as? String,
              let info = volume(mountPoint), info.fsType == "udf" || info.fsType == "cd9660" else { return nil }
        return (wholeDisk(devEntry), URL(fileURLWithPath: mountPoint, isDirectory: true), info)
    }

    /// "/dev/disk7s1" becomes "/dev/disk7": detaching the whole disk takes every slice with it.
    private static func wholeDisk(_ devEntry: String) -> String {
        devEntry.replacingOccurrences(of: #"s\d+$"#, with: "", options: .regularExpression)
    }

    private static func entities(_ plist: Data) -> [[String: Any]]? {
        let object = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
        return object?["system-entities"] as? [[String: Any]]
    }

    /// Picks the ISO 9660 / UDF entity and its whole-disk device from `hdiutil attach -plist` output.
    static func parse(attachPlist: Data, fsType: (String) -> VolumeInfo? = volumeInfo) -> (device: String, mountPoint: URL)? {
        entities(attachPlist)?.compactMap({ isoVolume(in: $0, fsType) }).first.map { ($0.device, $0.mountPoint) }
    }

    private static func anyDevice(attachPlist: Data) -> String? {
        entities(attachPlist)?.lazy.compactMap({ $0["dev-entry"] as? String }).first.map(wholeDisk)
    }

    /// Looks for `imagePath` among the images `hdiutil info -plist` lists. An existing attachment is
    /// reused only if it is read-only, ours, and mounted read-only and owned by us.
    static func parse(infoPlist: Data, imagePath: String, fsType: (String) -> VolumeInfo? = volumeInfo) -> Existing {
        guard let plist = try? PropertyListSerialization.propertyList(from: infoPlist, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return .notAttached }
        let wanted = DiskImages.realPath(imagePath)
        for image in images {
            guard let path = image["image-path"] as? String, DiskImages.realPath(path) == wanted else { continue }
            let entities = image["system-entities"] as? [[String: Any]] ?? []
            guard let found = entities.compactMap({ isoVolume(in: $0, fsType) }).first else { return .unreadable }
            let me = getuid()
            guard image["writeable"] as? Bool == false, (image["owner-uid"] as? NSNumber)?.uint32Value == me,
                  found.info.readOnly, found.info.ownerUID == me else { return .untrusted }
            return .mounted(device: found.device, mountPoint: found.mountPoint)
        }
        return .notAttached
    }

    private static func hdiutilDetach(_ device: String) -> Bool {
        if case .exited(0, _, _)? = try? Subprocess.run("/usr/bin/hdiutil", ["detach", device], timeout: 60) { return true }
        if case .exited(0, _, _)? = try? Subprocess.run("/usr/bin/hdiutil", ["detach", "-force", device], timeout: 60) { return true }
        return false
    }

    private static func forceDetach(_ device: String) { _ = hdiutilDetach(device) }

    /// Releases this mount. The last user of an attachment made by this process detaches it, which
    /// blocks while hdiutil runs. Returns false when that detach failed; calling again retries it.
    /// It holds the registry lock meanwhile, so a slow detach delays the next `IsoMount.init`.
    @discardableResult
    public func detach() -> Bool {
        Self.registryLock.lock()
        defer { Self.registryLock.unlock() }
        guard !released else { return true }
        // A missing key means the attachment is already gone (e.g. adopted, then ejected elsewhere).
        if let entry = Self.registry[key] {
            if entry.users <= 1 {
                if entry.owned {
                    // Detached elsewhere, its disk number may be another image's by now: detach only our own.
                    let current: String?
                    do { current = try DiskImages.device(ofImage: isoPath) } catch { return false }
                    if current == device, !Self.hdiutilDetach(device) { return false }
                }
                Self.registry[key] = nil
            } else {
                Self.registry[key] = (entry.users - 1, entry.owned)
            }
        }
        released = true
        return true
    }

    deinit { detach() }
}
