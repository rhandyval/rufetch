import Foundation

/// Something an image can be written to: a raw disk in the helper, a file in tests.
public protocol BlockDevice: AnyObject {
    var name: String { get }
    /// Writes the whole buffer at `offset` or throws.
    func write(_ buffer: UnsafeRawBufferPointer, at offset: UInt64) throws
    /// Fills the whole buffer from `offset` or throws.
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws
    /// Flushes data to the medium.
    func synchronize() throws
}

public enum DeviceError: Error, Equatable, CustomStringConvertible {
    case open(String, Int32)
    case io(String, Int32)
    case shortIO(String)

    public var description: String {
        switch self {
        case .open(let name, let code): return "\(name): cannot open (\(DeviceError.explain(code)))"
        case .io(let name, let code): return "\(name): \(DeviceError.explain(code))"
        case .shortIO(let name): return "\(name): the drive is smaller than expected"
        }
    }

    static func explain(_ code: Int32) -> String {
        switch code {
        case ENXIO, ENODEV: return "the drive was disconnected"
        case EIO: return "input/output error (the drive may be failing)"
        case EACCES: return "permission denied"
        // TCC: raw access to a drive needs Full Disk Access for the app that started the helper.
        case EPERM: return "macOS blocked access to the drive. Turn on RufEtch in System Settings → Privacy & Security → Full Disk Access, then try again"
        case EBUSY: return "the drive is in use by another program"
        case EROFS: return "the drive is write-protected"
        default: return String(cString: strerror(code))
        }
    }
}

/// A file or raw device node (`/dev/rdiskN`) accessed with pread/pwrite.
public final class FileBlockDevice: BlockDevice {
    public let name: String
    private let fd: Int32
    private let isCharacterDevice: Bool
    /// `_IO('d', 22)` from <sys/disk.h>; flushes the drive's write cache.
    private static let DKIOCSYNCHRONIZECACHE: UInt = 0x2000_6416

    public init(path: String, name: String? = nil) throws {
        self.name = name ?? (path as NSString).lastPathComponent
        fd = open(path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw DeviceError.open(self.name, errno) }
        var st = stat()
        fstat(fd, &st)
        isCharacterDevice = (st.st_mode & S_IFMT) == S_IFCHR
        _ = fcntl(fd, F_NOCACHE, 1)
    }

    deinit { close(fd) }

    public func write(_ buffer: UnsafeRawBufferPointer, at offset: UInt64) throws {
        var done = 0
        while done < buffer.count {
            let n = pwrite(fd, buffer.baseAddress! + done, buffer.count - done, off_t(offset) + off_t(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw DeviceError.io(name, errno)
            }
            if n == 0 { throw DeviceError.shortIO(name) }
            done += n
        }
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws {
        var done = 0
        while done < buffer.count {
            let n = pread(fd, buffer.baseAddress! + done, buffer.count - done, off_t(offset) + off_t(done))
            if n < 0 {
                if errno == EINTR { continue }
                throw DeviceError.io(name, errno)
            }
            if n == 0 { throw DeviceError.shortIO(name) }
            done += n
        }
    }

    public func synchronize() throws {
        if isCharacterDevice {
            // Other errors (e.g. ENOTTY/ENOTSUP from USB bridges) mean the flush is
            // unsupported, not that data was lost.
            if ioctl(fd, FileBlockDevice.DKIOCSYNCHRONIZECACHE) != 0, errno == EIO || errno == ENXIO {
                throw DeviceError.io(name, errno)
            }
        } else if fsync(fd) != 0 {
            throw DeviceError.io(name, errno)
        }
    }
}
