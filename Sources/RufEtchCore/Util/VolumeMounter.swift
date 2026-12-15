import Foundation

public enum VolumeError: Error, Equatable, CustomStringConvertible {
    case diskutil(String)

    public var description: String {
        switch self {
        case .diskutil(let message): return message
        }
    }
}

/// Mount, unmount and eject through diskutil as the current user, which macOS allows for removable drives.
public enum VolumeMounter {
    static let timeout: TimeInterval = 120

    /// Mounts `bsdName` (e.g. "disk4s1") at a new private directory, hidden from Finder. If macOS
    /// already mounted the volume elsewhere (diskutil then succeeds without mounting at our
    /// directory), it is unmounted and mounted again here.
    public static func mountPrivately(_ bsdName: String, readOnly: Bool = false) throws -> URL {
        for attempt in 0..<2 {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("rufetch-vol-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            do {
                try diskutil(["mount"] + (readOnly ? ["readOnly"] : [])
                    + ["-mountOptions", "nobrowse", "-mountPoint", dir.path, "/dev/\(bsdName)"])
            } catch {
                removeEmptyDirectory(dir)
                // macOS may have mounted it publicly meanwhile (a late auto-mount): free it and try once more.
                guard attempt == 0 else { throw error }
                try? unmountWherever(bsdName)
                continue
            }
            if mountedDevice(at: dir) == "/dev/\(bsdName)" { return dir }
            removeEmptyDirectory(dir)
            if attempt == 0 { try unmountWherever(bsdName) }
        }
        throw VolumeError.diskutil("\(bsdName): could not mount the drive privately. Eject it, plug it in again and retry.")
    }

    /// Mounts `bsdName` where Finder shows it: a freshly formatted drive the user keeps attached.
    public static func mountPublicly(_ bsdName: String) throws {
        try diskutil(["mount", "/dev/\(bsdName)"])
    }

    /// Unmounting also flushes everything written to the volume.
    public static func unmount(_ mountPoint: URL) throws {
        try diskutil(["unmount", mountPoint.path])
        removeEmptyDirectory(mountPoint)
    }

    /// A scanner holding a file open makes `diskutil unmount` dissent for a while, so retry. On
    /// failure the volume is force-unmounted anyway (a hidden private mount would hold unflushed
    /// data and Finder could not eject it); `discarding` means the caller is cleaning up after an
    /// error and does not need to hear about it.
    public static func unmountReliably(_ mountPoint: URL, discarding: Bool) throws {
        var lastError: Error?
        for attempt in 0..<5 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 1) }
            do {
                try diskutil(["unmount", mountPoint.path])
                removeEmptyDirectory(mountPoint)
                return
            } catch { lastError = error }
        }
        forceUnmount(mountPoint)
        if discarding { return }
        throw VolumeError.diskutil("Could not finish writing to the drive: \(lastError.map { "\($0)" } ?? "unmount failed"). "
                                   + "Close any app that may be scanning the drive, then eject it.")
    }

    /// Error-path cleanup: unmounts even if something holds the volume open.
    public static func forceUnmount(_ mountPoint: URL) {
        _ = try? diskutil(["unmount", "force", mountPoint.path])
        removeEmptyDirectory(mountPoint)
    }

    /// `rmdir` fails with EBUSY or ENOTEMPTY on a mount point, unlike `FileManager.removeItem`,
    /// which would delete every file on a mounted volume.
    private static func removeEmptyDirectory(_ dir: URL) { _ = rmdir(dir.path) }

    private static func mountedDevice(at dir: URL) -> String? {
        var info = statfs()
        guard statfs(dir.path, &info) == 0 else { return nil }
        return withUnsafePointer(to: &info.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }

    /// Spotlight or Finder may dissent for a moment, so retry for about 3 s.
    private static func unmountWherever(_ bsdName: String) throws {
        // An earlier private mount of ours leaves its directory behind once unmounted.
        let previous = DiskArbitrationReader.description(bsdName: bsdName)?["DAVolumePath"] as? URL
        var lastError: Error?
        for attempt in 0..<6 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.6) }
            do {
                try diskutil(["unmount", "/dev/\(bsdName)"])
                if let previous, previous.lastPathComponent.hasPrefix("rufetch-vol-") { removeEmptyDirectory(previous) }
                return
            } catch { lastError = error }
        }
        throw lastError ?? VolumeError.diskutil("\(bsdName): could not be unmounted")
    }

    public static func eject(_ wholeDisk: String) throws {
        try diskutil(["eject", "/dev/\(wholeDisk)"])
    }

    private static func diskutil(_ arguments: [String]) throws {
        switch try Subprocess.run("/usr/sbin/diskutil", arguments, timeout: timeout) {
        case .exited(0, _, _):
            return
        case .exited(let status, let stdout, let stderr):
            let text = Subprocess.combined(stdout: stdout, stderr: stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            throw VolumeError.diskutil(text.isEmpty ? "diskutil \(arguments[0]) failed (\(status))" : text)
        case .timedOut:
            throw VolumeError.diskutil("diskutil \(arguments[0]) timed out")
        }
    }
}
