import CryptoKit
import Foundation

public enum FlashError: Error, Equatable, CustomStringConvertible {
    case cancelled
    case emptyImage
    case duplicateDeviceNames
    /// Device name → reason.
    case allTargetsFailed([String: String])

    public var description: String {
        switch self {
        case .cancelled: return "Flashing was cancelled."
        case .emptyImage: return "The image is empty."
        case .duplicateDeviceNames: return "Each target must be a different drive."
        case .allTargetsFailed(let failures):
            return failures.sorted { $0.key < $1.key }.map(\.value).joined(separator: "\n")
        }
    }
}

public struct FlashResult: Equatable, Sendable {
    public var sha256: String
    public var bytesWritten: UInt64
    /// Device name → reason, for targets that failed while others succeeded.
    public var failed: [String: String]
    /// Names of the devices that finished, in input order.
    public var succeeded: [String]
    /// True only when read-back verification ran and passed for the survivors.
    public var verified: Bool
}

/// Streams an image to one or more devices in lockstep, hashing what it
/// writes, then optionally reads every device back and compares hashes.
public final class FlashEngine {
    public let chunkSize: Int
    private let isCancelled: () -> Bool
    private let onProgress: (ProgressSnapshot) -> Void
    private let onTargetFailed: (String, String) -> Void
    private let clock: () -> Double

    public static let defaultChunkSize = 4 << 20

    /// Whether `run` can use `sectorSize`: a positive power of two that divides the chunk size.
    public static func isValidSectorSize(_ sectorSize: Int, chunkSize: Int = defaultChunkSize) -> Bool {
        sectorSize > 0 && sectorSize & (sectorSize - 1) == 0 && chunkSize % sectorSize == 0
    }

    public init(chunkSize: Int = defaultChunkSize,
                isCancelled: @escaping () -> Bool = { false },
                onProgress: @escaping (ProgressSnapshot) -> Void = { _ in },
                onTargetFailed: @escaping (String, String) -> Void = { _, _ in },
                clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.chunkSize = chunkSize
        self.isCancelled = isCancelled
        self.onProgress = onProgress
        self.onTargetFailed = onTargetFailed
        self.clock = clock
    }

    public func run(image: ImageReader, devices: [BlockDevice], sectorSize: Int = 512,
                    verify: Bool) throws -> FlashResult {
        guard Set(devices.map(\.name)).count == devices.count else { throw FlashError.duplicateDeviceNames }
        precondition(chunkSize % sectorSize == 0, "chunk size must be a multiple of the sector size")
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunkSize, alignment: 4096)
        defer { buffer.deallocate() }
        var alive = devices
        var failed: [String: String] = [:]
        var hasher = SHA256()
        var tracker = ProgressTracker()
        var offset: UInt64 = 0

        while true {
            if isCancelled() { throw FlashError.cancelled }
            let n = try fill(buffer, from: image)
            if n == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
            let padded = roundUp(n, to: sectorSize)
            if padded > n { memset(buffer.baseAddress! + n, 0, padded - n) }
            let chunk = UnsafeRawBufferPointer(rebasing: buffer[0..<padded])
            let at = offset
            drop(forEach(alive) { _, device in try device.write(chunk, at: at) }, from: &alive, into: &failed)
            if alive.isEmpty { throw FlashError.allTargetsFailed(failed) }
            offset += UInt64(n)
            let hint = image.sourceSize > 0 ? Double(image.sourceConsumed) / Double(image.sourceSize) : nil
            onProgress(tracker.snapshot(phase: .writing, bytesDone: offset, bytesTotal: image.uncompressedSize,
                                        fractionHint: hint, now: clock()))
            if n < chunkSize { break }
        }
        if offset == 0 { throw FlashError.emptyImage }
        if let declared = image.uncompressedSize, declared != offset {
            throw ImageError.corrupt("the image ended before its declared size (\(offset) of \(declared) bytes)")
        }

        drop(forEach(alive) { _, device in try device.synchronize() }, from: &alive, into: &failed)
        if alive.isEmpty { throw FlashError.allTargetsFailed(failed) }
        let digest = hex(hasher.finalize())
        if isCancelled() { throw FlashError.cancelled }

        var verified = false
        if verify {
            tracker.reset()
            try verifyAll(&alive, &failed, total: offset, expected: digest, sectorSize: sectorSize, tracker: &tracker)
            if alive.isEmpty { throw FlashError.allTargetsFailed(failed) }
            verified = true
        }
        return FlashResult(sha256: digest, bytesWritten: offset, failed: failed,
                           succeeded: alive.map(\.name), verified: verified)
    }

    /// Per-device read-back state; each is touched by one thread at a time.
    private final class Reader {
        var hasher = SHA256()
        let buffer: UnsafeMutableRawBufferPointer
        init(size: Int) { buffer = .allocate(byteCount: size, alignment: 4096) }
        deinit { buffer.deallocate() }
    }

    private func verifyAll(_ alive: inout [BlockDevice], _ failed: inout [String: String], total: UInt64,
                           expected: String, sectorSize: Int, tracker: inout ProgressTracker) throws {
        var readers = alive.map { _ in Reader(size: chunkSize) }
        var done: UInt64 = 0
        onProgress(tracker.snapshot(phase: .verifying, bytesDone: 0, bytesTotal: total, fractionHint: nil, now: clock()))
        while done < total {
            if isCancelled() { throw FlashError.cancelled }
            let n = Int(min(UInt64(chunkSize), total - done))
            let padded = roundUp(n, to: sectorSize)
            let at = done
            let current = readers
            let errors = forEach(alive) { i, device in
                let state = current[i]
                let region = UnsafeMutableRawBufferPointer(rebasing: state.buffer[0..<padded])
                try device.read(into: region, at: at)
                state.hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: state.buffer[0..<n]))
            }
            for i in errors.keys.sorted(by: >) { readers.remove(at: i) }
            drop(errors, from: &alive, into: &failed)
            if alive.isEmpty { return }
            done += UInt64(n)
            onProgress(tracker.snapshot(phase: .verifying, bytesDone: done, bytesTotal: total,
                                        fractionHint: nil, now: clock()))
        }
        var mismatched: [Int: Error] = [:]
        for i in alive.indices where hex(readers[i].hasher.finalize()) != expected {
            mismatched[i] = VerificationMismatch()
        }
        drop(mismatched, from: &alive, into: &failed)
    }

    private struct VerificationMismatch: Error, CustomStringConvertible {
        var description: String { "Verification failed: the data on the drive does not match the image." }
    }

    /// Reads until the buffer is full or the image ends.
    private func fill(_ buffer: UnsafeMutableRawBufferPointer, from image: ImageReader) throws -> Int {
        var total = 0
        while total < buffer.count {
            let n = try image.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[total...]))
            if n == 0 { break }
            total += n
        }
        return total
    }

    /// Runs `body` for every device (concurrently when there are several) and
    /// returns the errors by device index.
    private func forEach(_ devices: [BlockDevice],
                         _ body: @escaping (Int, BlockDevice) throws -> Void) -> [Int: Error] {
        if devices.count == 1 {
            do { try body(0, devices[0]); return [:] } catch { return [0: error] }
        }
        let lock = NSLock()
        var errors: [Int: Error] = [:]
        let group = DispatchGroup()
        for (i, device) in devices.enumerated() {
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                do { try body(i, device) } catch {
                    lock.lock(); errors[i] = error; lock.unlock()
                }
            }
        }
        group.wait()
        return errors
    }

    private func drop(_ errors: [Int: Error], from alive: inout [BlockDevice], into failed: inout [String: String]) {
        for i in errors.keys.sorted(by: >) {
            let name = alive[i].name
            let reason = String(describing: errors[i]!)
            failed[name] = reason
            onTargetFailed(name, reason)
            alive.remove(at: i)
        }
    }

    private func roundUp(_ n: Int, to multiple: Int) -> Int { (n + multiple - 1) / multiple * multiple }

    private func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
}
