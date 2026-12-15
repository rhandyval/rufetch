import CryptoKit
import Foundation

/// What to put on the drive: every file of the source (a Windows install image may be split into .swm
/// parts instead), plus extra files that replace the source's own (patched boot menus, autounattend.xml).
public struct CopyPlan: Sendable {
    public var source: MediaSource
    /// The install image to split into parts under 4 GB, relative to the source; nil copies every file as is.
    public var splitImage: String?
    public var partSize: UInt64
    /// Files to create, e.g. ["autounattend.xml": …]; they replace same-named files of the source.
    public var extraFiles: [String: Data]

    public init(source: MediaSource, splitImage: String? = nil, partSize: UInt64 = WimSplitter.defaultPartSize,
                extraFiles: [String: Data] = [:]) {
        self.source = source
        self.splitImage = splitImage
        self.partSize = partSize
        self.extraFiles = extraFiles
    }

    /// A Windows installer mounted at `sourceRoot`.
    public init(sourceRoot: URL, installImage: String, splitInstallImage: Bool,
                partSize: UInt64 = WimSplitter.defaultPartSize, extraFiles: [String: Data] = [:]) {
        self.init(source: DirectorySource(root: sourceRoot), splitImage: splitInstallImage ? installImage : nil,
                  partSize: partSize, extraFiles: extraFiles)
    }
}

public enum MediaWriteError: Error, Equatable, CustomStringConvertible {
    case sizeChanged(String)
    case mismatch(String)
    case readBack(String, String)
    case tooLargeForFAT32(String)
    case notLocal(String)

    public var description: String {
        switch self {
        case .sizeChanged(let path): return "\(path) changed size while it was being copied."
        case .mismatch(let path):
            return "Verification failed: \(path) on the drive differs from what was written. The drive may be faulty."
        case .readBack(let path, let reason):
            return "Cannot read \(path) back from the drive (\(reason)). The drive may be faulty."
        case .tooLargeForFAT32(let path): return "\(path) is larger than 4 GB, which FAT32 cannot hold."
        case .notLocal(let path): return "\(path) can only be split from a mounted volume."
        }
    }
}

/// Copies an installer (Windows, or a Linux ISO in ISO mode) onto a mounted FAT32 volume and reads it
/// back. Runs as the user.
public final class MediaWriter {
    static let chunkSize = 4 << 20
    private let isCancelled: () -> Bool
    private let onProgress: (ProgressSnapshot) -> Void
    private var tracker = ProgressTracker()
    private var lastReport = 0.0

    public init(isCancelled: @escaping () -> Bool, onProgress: @escaping (ProgressSnapshot) -> Void) {
        self.isCancelled = isCancelled
        self.onProgress = onProgress
    }

    /// Returns every file written, with its hash, for `verify`.
    public func write(_ plan: CopyPlan, to volume: URL) throws -> [WrittenFile] {
        let tree = try plan.source.scan()
        let replaced = Set(plan.extraFiles.keys.map { $0.lowercased() })
        let splitImage = plan.splitImage
        let files = tree.files.filter { $0.path != splitImage && !replaced.contains($0.path.lowercased()) }
        if let big = files.first(where: { $0.size > FAT32.maxFileSize }) { throw MediaWriteError.tooLargeForFAT32(big.path) }
        let imageSize = tree.files.first { $0.path == splitImage }?.size ?? 0
        let total = files.reduce(0) { $0 + $1.size } + imageSize
            + plan.extraFiles.values.reduce(0) { $0 + UInt64($1.count) }
        var done: UInt64 = 0
        tracker.reset()
        report(.copying, done, total, detail: nil, force: true)

        for directory in tree.directories {
            try FileManager.default.createDirectory(at: volume.appendingPathComponent(directory),
                                                    withIntermediateDirectories: true)
        }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.chunkSize, alignment: 4096)
        defer { buffer.deallocate() }
        var written: [WrittenFile] = []
        for file in files {
            let reader = try plan.source.open(file.path)
            let writer = try HashingFileWriter(path: volume.appendingPathComponent(file.path).path)
            while true {
                if isCancelled() { throw FlashError.cancelled }
                let n = try reader.read(into: buffer)
                if n == 0 { break }
                try writer.write(UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
                done += UInt64(n)
                report(.copying, done, total, detail: file.path)
            }
            let result = try writer.finish()
            guard result.size == file.size else { throw MediaWriteError.sizeChanged(file.path) }
            written.append(WrittenFile(path: file.path, size: result.size, sha256: result.sha256))
        }
        if let image = splitImage {
            guard let local = plan.source.localPath(image) else { throw MediaWriteError.notLocal(image) }
            let directory = (image as NSString).deletingLastPathComponent
            let base = ((image as NSString).lastPathComponent as NSString).deletingPathExtension + ".swm"
            let start = done
            written += try WimSplitter.split(
                source: local,
                into: volume.appendingPathComponent(directory), baseName: base, reportedDirectory: directory,
                maxPartSize: plan.partSize, isCancelled: isCancelled) { progress in
                    done = start + progress.bytesDone
                    report(.copying, done, total, detail: "Splitting \(image) (part \(progress.part) of \(progress.partCount))")
                }
        }
        for (path, data) in plan.extraFiles.sorted(by: { $0.key < $1.key }) {
            let url = volume.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let writer = try HashingFileWriter(path: url.path)
            try data.withUnsafeBytes { try writer.write($0) }
            let result = try writer.finish()
            written.append(WrittenFile(path: path, size: result.size, sha256: result.sha256))
        }
        report(.copying, total, total, detail: nil, force: true)
        return written
    }

    /// Reads every written file back and compares size and SHA-256.
    public func verify(_ files: [WrittenFile], in volume: URL) throws {
        let total = files.reduce(UInt64(0)) { $0 + $1.size }
        var done: UInt64 = 0
        tracker.reset()
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.chunkSize, alignment: 4096)
        defer { buffer.deallocate() }
        for file in files {
            let path = volume.appendingPathComponent(file.path).path
            var hasher = SHA256()
            var size: UInt64 = 0
            do {
                let reader = try FileImageReader(path: path, noCache: true)
                while true {
                    if isCancelled() { throw FlashError.cancelled }
                    let n = try reader.read(into: buffer)
                    if n == 0 { break }
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[0..<n]))
                    size += UInt64(n)
                    done += UInt64(n)
                    report(.verifying, done, total, detail: file.path)
                }
            } catch let error as ImageError {
                // The temp mount path would only confuse; name the file as the user knows it.
                throw MediaWriteError.readBack(file.path, Self.reason(error, path: path))
            }
            guard size == file.size, sha256Hex(hasher.finalize()) == file.sha256 else {
                throw MediaWriteError.mismatch(file.path)
            }
        }
        report(.verifying, total, total, detail: nil, force: true)
    }

    private static func reason(_ error: ImageError, path: String) -> String {
        switch error {
        case .cannotOpen(let text), .readFailed(let text), .corrupt(let text), .unsupported(let text):
            return text.replacingOccurrences(of: path + ": ", with: "").replacingOccurrences(of: path, with: "the file")
        case .noImageInArchive: return "no data"
        }
    }

    /// `detail` is only evaluated when a report is due: the splitter calls back about 100k times.
    private func report(_ phase: FlashPhase, _ done: UInt64, _ total: UInt64, detail: @autoclosure () -> String?,
                        force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastReport >= 0.2 else { return }
        lastReport = now
        onProgress(tracker.snapshot(phase: phase, bytesDone: done, bytesTotal: total, fractionHint: nil, now: now,
                                    detail: detail()))
    }
}
