import CryptoKit
import Foundation

/// A file RufEtch wrote and what its contents hash to, for read-back verification.
public struct WrittenFile: Equatable, Sendable {
    /// Path relative to the volume root, with "/" separators.
    public var path: String
    public var size: UInt64
    public var sha256: String

    public init(path: String, size: UInt64, sha256: String) {
        self.path = path
        self.size = size
        self.sha256 = sha256
    }
}

public enum FileWriteError: Error, Equatable, CustomStringConvertible {
    case create(String, Int32)
    case write(String, Int32)

    public var description: String {
        switch self {
        case .create(let path, let code):
            let name = (path as NSString).lastPathComponent
            if code == EEXIST { return "\(name) already exists on the drive" }
            return "Cannot create \(name): \(FileWriteError.explain(code))"
        case .write(let path, let code):
            return "Cannot write \((path as NSString).lastPathComponent): \(FileWriteError.explain(code))"
        }
    }

    static func explain(_ code: Int32) -> String {
        code == ENOSPC ? "the drive is full" : DeviceError.explain(code)
    }
}

func sha256Hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

/// Creates a new file and hashes everything written to it.
final class HashingFileWriter {
    let path: String
    private let fd: Int32
    private var hasher = SHA256()
    private var size: UInt64 = 0
    private var closed = false

    init(path: String) throws {
        self.path = path
        fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw FileWriteError.create(path, errno) }
        // Keep gigabytes of copied data out of the page cache.
        _ = fcntl(fd, F_NOCACHE, 1)
    }

    deinit { if !closed { close(fd) } }

    func write(_ buffer: UnsafeRawBufferPointer) throws {
        precondition(!closed)
        guard buffer.count > 0 else { return }
        var done = 0
        while done < buffer.count {
            let n = Darwin.write(fd, buffer.baseAddress! + done, buffer.count - done)
            if n < 0 {
                if errno == EINTR { continue }
                throw FileWriteError.write(path, errno)
            }
            done += n
        }
        hasher.update(bufferPointer: buffer)
        size += UInt64(buffer.count)
    }

    /// Closes the file. Unmounting the volume afterwards flushes everything to the drive at once,
    /// which is much faster than syncing each of an ISO's ~1000 files.
    func finish() throws -> (size: UInt64, sha256: String) {
        precondition(!closed)
        closed = true
        guard close(fd) == 0 else { throw FileWriteError.write(path, errno) }
        return (size, sha256Hex(hasher.finalize()))
    }
}
