import Foundation

public enum SparseVolumeError: Error, Equatable, CustomStringConvertible {
    case missingTool(String)
    case tool(String, String)
    case io(String)

    public var description: String {
        switch self {
        case .missingTool(let path):
            return "RufEtch is incomplete: \((path as NSString).lastPathComponent) is missing next to the helper."
        case .tool(let name, let output): return "\(name) failed: \(output)"
        case .io(let detail): return "Could not prepare the file system in a temporary file (\(detail))."
        }
    }
}

/// A new directory that only this user can open (mkdtemp makes it 0700), removed with its contents.
public final class PrivateDirectory {
    public let url: URL

    public init(prefix: String) throws {
        var template = Array(FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix).XXXXXX").path.utf8CString)
        guard mkdtemp(&template) != nil else {
            throw SparseVolumeError.io("temporary directory: \(String(cString: strerror(errno)))")
        }
        url = URL(fileURLWithPath: String(cString: template), isDirectory: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// A file system built in a sparse file, to be copied onto a partition by its data extents only. The
/// helper writes it in the same pass as the partition table, so macOS never sees the partition
/// unformatted. The file is deleted with this object.
public final class SparseVolume {
    /// A fresh file system writes far less (journal, tables); more means sparse files are not working.
    public static let maxData: UInt64 = 4 << 30
    static let toolTimeout: TimeInterval = 600

    public let path: String
    public let size: UInt64

    init(path: String, size: UInt64) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SparseVolumeError.io("\(path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        guard ftruncate(fd, off_t(size)) == 0 else {
            let reason = String(cString: strerror(errno))
            unlink(path)
            throw SparseVolumeError.io("\(path): \(reason)")
        }
        self.path = path
        self.size = size
    }

    deinit { unlink(path) }

    /// Byte ranges that hold data, widened to whole 4 KiB blocks. The holes read as zeros and are not written.
    public func extents() throws -> [Range<UInt64>] {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw SparseVolumeError.io(String(cString: strerror(errno))) }
        defer { close(fd) }
        var ranges: [Range<UInt64>] = []
        var offset: off_t = 0
        while UInt64(offset) < size {
            let data = lseek(fd, offset, SEEK_DATA)
            if data < 0 {
                if errno == ENXIO { break }   // nothing but holes from here on
                throw SparseVolumeError.io("SEEK_DATA: \(String(cString: strerror(errno)))")
            }
            let hole = lseek(fd, data, SEEK_HOLE)
            guard hole > data else { throw SparseVolumeError.io("SEEK_HOLE: \(String(cString: strerror(errno)))") }
            let start = UInt64(data) / 4096 * 4096
            let end = min(size, (UInt64(hole) + 4095) / 4096 * 4096)
            if let last = ranges.last, last.upperBound >= start {
                ranges[ranges.count - 1] = last.lowerBound..<max(last.upperBound, end)
            } else {
                ranges.append(start..<end)
            }
            offset = hole
        }
        return ranges
    }

    /// The data extents, refused above `limit` bytes; checked before the drive is touched.
    public func checkedExtents(limit: UInt64 = SparseVolume.maxData) throws -> [Range<UInt64>] {
        let ranges = try extents()
        let total = ranges.reduce(UInt64(0)) { $0 + UInt64($1.count) }
        guard total <= limit else {
            throw SparseVolumeError.io("\(total) bytes of data; the temporary file is not sparse")
        }
        return ranges
    }

    /// Copies `ranges` (from `checkedExtents()`) to `device`, `offset` bytes in (the partition start).
    /// Returns the bytes written.
    @discardableResult
    public func write(_ ranges: [Range<UInt64>], to device: BlockDevice, at offset: UInt64,
                      isCancelled: () -> Bool) throws -> UInt64 {
        let total = ranges.reduce(UInt64(0)) { $0 + UInt64($1.count) }
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw SparseVolumeError.io(String(cString: strerror(errno))) }
        defer { close(fd) }
        let chunk = 4 << 20
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 4096)
        defer { buffer.deallocate() }
        for range in ranges {
            var position = range.lowerBound
            while position < range.upperBound {
                if isCancelled() { throw FlashError.cancelled }
                let count = Int(min(UInt64(chunk), range.upperBound - position))
                var done = 0
                while done < count {
                    let n = pread(fd, buffer.baseAddress! + done, count - done, off_t(position) + off_t(done))
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else {
                        throw SparseVolumeError.io("read: \(n < 0 ? String(cString: strerror(errno)) : "end of file")")
                    }
                    done += n
                }
                try device.write(UnsafeRawBufferPointer(rebasing: buffer[0..<count]), at: offset + position)
                position += UInt64(count)
            }
        }
        return total
    }

    /// The persistence file system, made by the bundled mke2fs:
    /// - 4 KiB blocks ("-T default"); below 512 MB mke2fs would pick 1 KiB blocks and write four times as much;
    /// - inode tables left for the kernel to initialise;
    /// - the journal zeroed;
    /// - no discard: on the drive, the file's holes are not zeros;
    /// - orphan_file and metadata_csum_seed (e2fsprogs 1.47 defaults) off: older live systems' e2fsck refuses them.
    public static func ext4(size: UInt64, label: String, rootFiles: [String: Data], mke2fs: String,
                            in dir: URL) throws -> SparseVolume {
        guard FileManager.default.isExecutableFile(atPath: mke2fs) else { throw SparseVolumeError.missingTool(mke2fs) }
        let volume = try SparseVolume(path: dir.appendingPathComponent("ext4.img").path, size: size)
        var arguments = ["-q", "-F", "-t", "ext4", "-T", "default", "-O", "^orphan_file,^metadata_csum_seed",
                         "-L", label, "-E", "lazy_itable_init=1,lazy_journal_init=0,nodiscard"]
        if !rootFiles.isEmpty {
            let root = dir.appendingPathComponent("ext4-root")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o755])
            for (name, data) in rootFiles {
                guard FileManager.default.createFile(atPath: root.appendingPathComponent(name).path, contents: data,
                                                     attributes: [.posixPermissions: 0o644]) else {
                    throw SparseVolumeError.io("cannot create \(name)")
                }
            }
            arguments += ["-d", root.path]
        }
        // A configuration file that cannot exist selects mke2fs' built-in profile.
        try runTool(mke2fs, arguments + [volume.path],
                    environment: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                                  "MKE2FS_CONFIG": "/var/empty/rufetch-mke2fs.conf"])
        return volume
    }

    /// An exFAT file system, made by macOS' newfs_exfat. It needs a device, so the file is attached with
    /// hdiutil (never mounted) while it runs. `onAttach` gets the device's BSD name, so the helper can
    /// keep DiskArbitration from mounting it.
    public static func exFAT(size: UInt64, sectorSize: Int, label: String, in dir: URL,
                             onAttach: (String) -> Void = { _ in }) throws -> SparseVolume {
        let volume = try SparseVolume(path: dir.appendingPathComponent("exfat.img").path, size: size)
        let output = try runTool("/usr/bin/hdiutil", ["attach", "-plist", "-imagekey", "diskimage-class=CRawDiskImage",
                                                      "-nomount", "-noverify", "-noautofsck", volume.path])
        guard let plist = try? PropertyListSerialization.propertyList(from: Data(output.utf8), format: nil) as? [String: Any],
              let device = (plist["system-entities"] as? [[String: Any]])?.first?["dev-entry"] as? String else {
            try? detach(volume)
            throw SparseVolumeError.tool("hdiutil", "attach printed no device")
        }
        // newfs_exfat runs as root, so the device must still be our image's (disk numbers are reused).
        guard (try? DiskImages.device(ofImage: volume.path)) == device else {
            try? detach(volume)
            throw SparseVolumeError.tool("hdiutil", "\(device) is not the image it attached")
        }
        let bsdName = device.replacingOccurrences(of: "/dev/", with: "")
        onAttach(bsdName)
        do {
            try runTool("/sbin/newfs_exfat", ["-S", String(sectorSize), "-v", label, "/dev/r\(bsdName)"])
        } catch {
            try? detach(volume)
            throw error
        }
        // Detaching flushes the image; only then are its extents final.
        try detach(volume)
        return volume
    }

    /// Detaches `volume`'s image if it is still attached; looked up by path, as disk numbers are reused.
    private static func detach(_ volume: SparseVolume) throws {
        guard let device = try DiskImages.device(ofImage: volume.path) else { return }
        if (try? runTool("/usr/bin/hdiutil", ["detach", device])) != nil { return }
        guard try DiskImages.device(ofImage: volume.path) == device else { return }
        try runTool("/usr/bin/hdiutil", ["detach", "-force", device])
    }

    @discardableResult
    static func runTool(_ tool: String, _ arguments: [String], environment: [String: String]? = nil) throws -> String {
        let name = (tool as NSString).lastPathComponent
        switch try Subprocess.run(tool, arguments, timeout: toolTimeout, environment: environment) {
        case .exited(0, let stdout, _):
            return stdout
        case .exited(let status, let stdout, let stderr):
            let text = Subprocess.combined(stdout: stdout, stderr: stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            throw SparseVolumeError.tool(name, text.isEmpty ? "exit status \(status)" : text)
        case .timedOut:
            throw SparseVolumeError.tool(name, "timed out")
        }
    }
}
