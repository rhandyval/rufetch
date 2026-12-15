import CryptoKit
import Foundation
import Testing
@testable import RufEtchCore

private let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
let helperPath = packageRoot.appendingPathComponent(".build/debug/rufetch-helper").path
let mke2fsPath = packageRoot.appendingPathComponent(".build/debug/mke2fs").path
/// Built for the tests only: checks the ext4 file systems RufEtch makes.
let e2fsckPath = packageRoot.appendingPathComponent(".build/debug/e2fsck").path

/// Fills a test disk with random bytes, like a stick that held other data.
func fillWithNoise(_ bsdName: String, megabytes: Int) throws {
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: "/dev/r\(bsdName)"))
    defer { try? handle.close() }
    var chunk = Data(count: 1 << 20)
    for _ in 0..<megabytes {
        chunk.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
        try handle.write(contentsOf: chunk)
    }
}

func shell(_ tool: String, _ args: [String]) throws -> String {
    // hdiutil fails now and then while parallel suites create and attach images; setup steps retry.
    let retries = tool == "/usr/bin/hdiutil" && ["create", "attach", "makehybrid"].contains(args.first ?? "") ? 3 : 1
    for attempt in 1...retries {
        do { return try runOnce(tool, args) } catch where attempt < retries {
            Thread.sleep(forTimeInterval: 1)
        }
    }
    fatalError("unreachable")
}

private func runOnce(_ tool: String, _ args: [String]) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    try p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    guard p.terminationStatus == 0 else {
        throw NSError(domain: tool, code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: text])
    }
    return text
}

/// A blank disk image attached without mounting, so it looks like a raw drive.
/// hdiutil returns before DiskArbitration has published a new disk; on a busy Mac tests could look it up too early.
func waitUntilDiskArbitrationKnows(_ bsdName: String) {
    let deadline = Date().addingTimeInterval(10)
    while DiskArbitrationReader.drive(bsdName: bsdName) == nil && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.1)
    }
}

final class VirtualDisk {
    let dir: URL
    let bsdName: String
    let imagePath: String

    init(megabytes: Int) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("rf-it-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let base = dir.appendingPathComponent("disk").path
        _ = try shell("/usr/bin/hdiutil", ["create", "-quiet", "-size", "\(megabytes)m", "-layout", "NONE", "-o", base])
        let out = try shell("/usr/bin/hdiutil", ["attach", "-nomount", "-noverify", base + ".dmg"])
        bsdName = String(out.split(separator: " ").first!).replacingOccurrences(of: "/dev/", with: "")
        waitUntilDiskArbitrationKnows(bsdName)
        imagePath = base + ".dmg"
    }

    deinit {
        detachIfAttached(imagePath: imagePath)
        try? FileManager.default.removeItem(at: dir)
    }

    /// True while this image (not just a disk number that may have been reused) is attached.
    var isImageAttached: Bool { currentDevEntry(ofImage: imagePath) != nil }

    func readPrefix(_ count: Int) throws -> Data { try RufEtchIntegration.readPrefix(of: bsdName, count) }
}

enum RufEtchIntegration {
    static func readPrefix(of bsdName: String, _ count: Int) throws -> Data {
        let fh = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/r\(bsdName)"))
        defer { try? fh.close() }
        return try fh.read(upToCount: count) ?? Data()
    }
}

/// Runs the helper binary as the current user and collects its events and exit status.
/// The job and the open image descriptor go over the socket, like the real app does it.
/// `socketArgument` maps the server's socket path to what the helper is given (default: unchanged).
/// Pass `expectsConnection: false` when the helper must never connect.
func runHelper(_ job: JobSpec, imagePath: String, testMode: Bool = true,
                   closesServer: Bool = false, expectsConnection: Bool = true,
                   socketArgument: ((String) throws -> String)? = nil,
                   onFirstEvent: ((HelperServer) -> Void)? = nil) throws -> (events: [HelperEvent], status: Int32) {
    let imageFD = open(imagePath, O_RDONLY | O_CLOEXEC)
    guard imageFD >= 0 else { throw NSError(domain: "open", code: Int(errno)) }
    // HelperServer.start takes ownership of imageFD and closes it.
    let socketPath = HelperServer.makeSocketPath()
    let server = try HelperServer(socketPath: socketPath, requiredPeerUID: geteuid())
    defer { server.close() }
    let lock = NSLock()
    var events: [HelperEvent] = []
    var hookFired = false
    let finished = DispatchSemaphore(value: 0)
    server.start(greeting: .start(job), passing: imageFD, onEvent: { e in
        lock.lock()
        events.append(e)
        var fire = false
        if !hookFired { hookFired = true; fire = true }
        lock.unlock()
        if fire { onFirstEvent?(server) }
    }, onClose: { finished.signal() })
    let p = Process()
    p.executableURL = URL(fileURLWithPath: helperPath)
    p.arguments = ["--socket", try socketArgument?(socketPath) ?? socketPath]
    var env = ProcessInfo.processInfo.environment
    env["RUFETCH_TEST_MODE"] = testMode ? "1" : nil
    p.environment = env
    try p.run()
    // Watchdog: a hung helper must not hang the suite.
    DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
        if p.isRunning {
            p.terminate()
            Issue.record("helper still running after 60 s; terminated")
        }
    }
    p.waitUntilExit()
    // The close callback does not fire when the test closed the server itself.
    if !closesServer && expectsConnection { _ = finished.wait(timeout: .now() + 10) }
    lock.lock(); defer { lock.unlock() }
    return (events, p.terminationStatus)
}

/// `hdiutil info`, retried: it can fail for a moment while parallel suites attach and detach images,
/// and treating that as "nothing attached" makes tests flaky.
func hdiutilInfo() -> String {
    for attempt in 0..<5 {
        if attempt > 0 { Thread.sleep(forTimeInterval: 0.5) }
        if let out = try? shell("/usr/bin/hdiutil", ["info"]) { return out }
    }
    Issue.record("hdiutil info kept failing")
    return ""
}

/// Whole-disk dev-entry of an attached image, found by image path (BSD numbers get reused).
func currentDevEntry(ofImage imagePath: String) -> String? {
    let resolved = URL(fileURLWithPath: imagePath).resolvingSymlinksInPath().path
    for attempt in 0..<5 {
        if attempt > 0 { Thread.sleep(forTimeInterval: 0.5) }
        guard let out = try? shell("/usr/bin/hdiutil", ["info", "-plist"]),
              let plist = try? PropertyListSerialization.propertyList(from: Data(out.utf8), format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { continue }
        for image in images {
            guard let path = image["image-path"] as? String,
                  URL(fileURLWithPath: path).resolvingSymlinksInPath().path == resolved else { continue }
            let entities = image["system-entities"] as? [[String: Any]] ?? []
            return entities.compactMap { $0["dev-entry"] as? String }.min { $0.count < $1.count }
        }
        return nil
    }
    return nil
}

func detachIfAttached(imagePath: String) {
    // A detach can fail while DiskArbitration or a finishing helper still holds the disk; a leaked
    // image stays attached until reboot.
    for attempt in 0..<5 {
        guard let dev = currentDevEntry(ofImage: imagePath) else { return }
        if attempt > 0 { Thread.sleep(forTimeInterval: 1) }
        if (try? shell("/usr/bin/hdiutil", ["detach", "-force", dev])) != nil { return }
    }
    Issue.record("\(imagePath) could not be detached")
}

/// Behaves like a USB stick that macOS auto-mounted: an MBR disk with an old FAT volume, attached
/// with mounting enabled (but hidden from Finder).
final class MountedFatDisk {
    let dir: URL
    let bsdName: String
    let imagePath: String

    init(megabytes: Int, volumeName: String = "OLDVOL") throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("rf-it-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let base = dir.appendingPathComponent("stick").path
        _ = try shell("/usr/bin/hdiutil", ["create", "-quiet", "-size", "\(megabytes)m", "-fs", "MS-DOS",
                                           "-layout", "MBRSPUD", "-volname", volumeName, "-o", base])
        imagePath = base + ".dmg"
        let out = try shell("/usr/bin/hdiutil", ["attach", "-nobrowse", "-noverify", imagePath])
        let first = try #require(out.split(separator: "\n").first)
        bsdName = String(first.split(whereSeparator: { $0 == " " || $0 == "\t" }).first!).replacingOccurrences(of: "/dev/", with: "")
        waitUntilDiskArbitrationKnows(bsdName)
    }

    deinit {
        detachIfAttached(imagePath: imagePath)
        try? FileManager.default.removeItem(at: dir)
    }
}

/// `mount` lines for /dev/<bsdName> or any of its slices.
func publicMounts(of bsdName: String) -> [String] {
    ((try? shell("/sbin/mount", [])) ?? "").split(separator: "\n").map(String.init).filter {
        $0.hasPrefix("/dev/\(bsdName) on ") || $0.hasPrefix("/dev/\(bsdName)s")
    }
}

func isAttached(_ bsdName: String) -> Bool {
    hdiutilInfo().split(separator: "\n").contains { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).first == Substring("/dev/\(bsdName)") }
}

func patternData(megabytes: Int) -> Data {
    var block = [UInt8](repeating: 0, count: 1 << 20)
    for i in block.indices { block[i] = UInt8(truncatingIfNeeded: i &* 2654435761 >> 7) }
    var d = Data()
    for _ in 0..<megabytes { d.append(contentsOf: block) }
    return d
}

func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
