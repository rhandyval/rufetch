import Foundation
import Testing
@testable import RufEtchCore

/// A mounted APFS disk image: a GPT disk (like a Mac-formatted USB stick) plus the APFS
/// container disk macOS synthesizes on top of it, with its volume mounted.
private final class ApfsImage {
    let dir: URL
    /// The GPT whole disk, e.g. disk7.
    let physical: String
    /// The synthesized APFS container whole disk, e.g. disk8.
    let container: String

    init(megabytes: Int = 64) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("rf-it-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let base = dir.appendingPathComponent("apfs").path
        _ = try shell("/usr/bin/hdiutil", ["create", "-quiet", "-size", "\(megabytes)m", "-fs", "APFS",
                                           "-volname", "RFTEST", "-o", base])
        let out = try shell("/usr/bin/hdiutil", ["attach", "-noverify", base + ".dmg"])
        // Whole disks only ("/dev/diskN"), with the rest of their line.
        let wholes: [(name: String, line: Substring)] = out.split(separator: "\n").compactMap { line in
            guard let first = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).first,
                  first.range(of: #"^/dev/disk\d+$"#, options: .regularExpression) != nil else { return nil }
            return (String(first.dropFirst(5)), line)
        }
        guard let gpt = wholes.first(where: { $0.line.contains("GUID_partition_scheme") })?.name,
              let apfs = wholes.first(where: { $0.name != gpt })?.name else {
            detachIfAttached(imagePath: base + ".dmg")
            try? FileManager.default.removeItem(at: dir)
            throw NSError(domain: "ApfsImage", code: 1, userInfo: [NSLocalizedDescriptionKey: "unexpected attach output: \(out)"])
        }
        physical = gpt
        container = apfs
        waitUntilDiskArbitrationKnows(gpt)
        waitUntilDiskArbitrationKnows(apfs)
    }

    deinit {
        // By image path, not disk number: detaching frees both numbers, and a test running in parallel
        // can get one at once, which a second detach by number would then rip out.
        detachIfAttached(imagePath: dir.appendingPathComponent("apfs.dmg").path)
        try? FileManager.default.removeItem(at: dir)
    }

    var isVolumeMounted: Bool {
        ((try? shell("/sbin/mount", [])) ?? "").contains("/dev/\(container)s1 on ")
    }
}

private func terminalCount(_ events: [HelperEvent]) -> Int {
    events.filter { if case .done = $0 { return true }; if case .failed = $0 { return true }; return false }.count
}

@Suite(.serialized)
struct HelperIntegrationTests {
    @Test func helperIsBuilt() {
        #expect(FileManager.default.isExecutableFile(atPath: helperPath), "run `swift build` before the integration tests")
    }

    @Test func flashesCompressedImageToVirtualDisk() throws {
        let disk = try VirtualDisk(megabytes: 32)
        let work = disk.dir
        var bytes = [UInt8](repeating: 0, count: 8 << 20)
        for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 2654435761 >> 7) }
        let data = Data(bytes)
        let imagePath = work.appendingPathComponent("image.img").path
        try data.write(to: URL(fileURLWithPath: imagePath))
        _ = try shell("/usr/bin/gzip", [imagePath])
        let drive = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName))

        let events = try runHelper(JobSpec(operation: .flashImage(path: imagePath + ".gz"), targets: [drive.identity],
                                           verify: true, ejectOnSuccess: false, allowVirtualTargets: true),
                                   imagePath: imagePath + ".gz").events

        guard case .done(let digest, let written, let failed, let verified)? = events.last else {
            Issue.record("expected .done, got \(events)")
            return
        }
        #expect(digest == sha(data))
        #expect(written == UInt64(data.count))
        #expect(failed.isEmpty)
        #expect(verified)
        #expect(events.contains { if case .progress(let p) = $0 { return p.phase == .verifying } else { return false } })
        #expect(try disk.readPrefix(data.count) == data)
        // Phases: "preparing" as soon as the job is accepted, "finishing" once the data is written.
        let phases = events.compactMap { if case .progress(let p) = $0 { return p } else { return nil } }
        #expect(phases.first?.phase == .preparing)
        #expect(phases.first?.fraction == 0)
        #expect(phases.last?.phase == .finishing)
        #expect(phases.last?.fraction == 1)
        if case .progress(let p)? = events.first { #expect(p.phase == .preparing) } else { Issue.record("first event: \(events)") }
    }

    @Test func refusesChangedIdentity() throws {
        let disk = try VirtualDisk(megabytes: 16)
        let imagePath = disk.dir.appendingPathComponent("a.img").path
        try Data(repeating: 0xAB, count: 1 << 20).write(to: URL(fileURLWithPath: imagePath))
        var identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        identity.size += 512
        let events = try runHelper(JobSpec(operation: .flashImage(path: imagePath), targets: [identity], verify: false,
                                           ejectOnSuccess: false, allowVirtualTargets: true), imagePath: imagePath).events
        guard case .failed(let message)? = events.last else { Issue.record("expected .failed, got \(events)"); return }
        #expect(message.contains("changed"))
        #expect(try disk.readPrefix(512).allSatisfy { $0 == 0 })
    }

    @Test func refusesVirtualDiskUnlessAllowed() throws {
        let disk = try VirtualDisk(megabytes: 16)
        let imagePath = disk.dir.appendingPathComponent("a.img").path
        try Data(repeating: 0xAB, count: 1 << 20).write(to: URL(fileURLWithPath: imagePath))
        let identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let events = try runHelper(JobSpec(operation: .flashImage(path: imagePath), targets: [identity], verify: false,
                                           ejectOnSuccess: false, allowVirtualTargets: false), imagePath: imagePath).events
        guard case .failed(let message)? = events.last else { Issue.record("expected .failed, got \(events)"); return }
        #expect(message.contains("Disk image"))
    }

    @Test func refusesUnexpectedPeerOutsideTestMode() throws {
        let disk = try VirtualDisk(megabytes: 16)
        let imagePath = disk.dir.appendingPathComponent("a.img").path
        try Data(repeating: 0xAB, count: 1 << 20).write(to: URL(fileURLWithPath: imagePath))
        let identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let (events, status) = try runHelper(JobSpec(operation: .flashImage(path: imagePath), targets: [identity], verify: false,
                                                     ejectOnSuccess: false, allowVirtualTargets: true),
                                             imagePath: imagePath, testMode: false)
        // The helper hangs up without telling an unknown peer anything.
        #expect(events.isEmpty)
        #expect(status == 77)
        #expect(try disk.readPrefix(512).allSatisfy { $0 == 0 })
    }

    @Test func refusesSymlinkedSocket() throws {
        let disk = try VirtualDisk(megabytes: 16)
        let imagePath = disk.dir.appendingPathComponent("a.img").path
        try Data(repeating: 0xAB, count: 1 << 20).write(to: URL(fileURLWithPath: imagePath))
        let identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let link = HelperServer.makeSocketPath()
        defer { unlink(link) }
        let (events, status) = try runHelper(
            JobSpec(operation: .flashImage(path: imagePath), targets: [identity], verify: false,
                    ejectOnSuccess: false, allowVirtualTargets: true),
            imagePath: imagePath, expectsConnection: false,
            socketArgument: { real in
                try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
                return link
            })
        #expect(status == 69)
        #expect(events.isEmpty)
        #expect(try disk.readPrefix(512).allSatisfy { $0 == 0 })
    }

    @Test func flashesMountedApfsStick() throws {
        let stick = try ApfsImage()
        #expect(stick.isVolumeMounted)
        let data = patternData(megabytes: 8)
        let imagePath = stick.dir.appendingPathComponent("image.img").path
        try data.write(to: URL(fileURLWithPath: imagePath))
        let drive = try #require(DiskArbitrationReader.drive(bsdName: stick.physical))
        #expect(!drive.isSynthesized)
        #expect(try #require(DiskArbitrationReader.drive(bsdName: stick.container)).isSynthesized)

        let events = try runHelper(JobSpec(operation: .flashImage(path: imagePath), targets: [drive.identity],
                                           verify: true, ejectOnSuccess: false, allowVirtualTargets: true),
                                   imagePath: imagePath).events

        guard case .done(let digest, let written, let failed, let verified)? = events.last else {
            Issue.record("expected .done, got \(events)")
            return
        }
        #expect(digest == sha(data))
        #expect(written == UInt64(data.count))
        #expect(failed.isEmpty)
        #expect(verified)
        #expect(try RufEtchIntegration.readPrefix(of: stick.physical, data.count) == data)
    }

    @Test func refusesSynthesizedContainer() throws {
        let stick = try ApfsImage()
        let imagePath = stick.dir.appendingPathComponent("a.img").path
        try Data(repeating: 0xAB, count: 1 << 20).write(to: URL(fileURLWithPath: imagePath))
        let container = try #require(DiskArbitrationReader.drive(bsdName: stick.container))
        // The partition table only: the mounted APFS volume itself writes from 20 KiB on.
        let before = try RufEtchIntegration.readPrefix(of: stick.physical, 16 << 10)
        let events = try runHelper(JobSpec(operation: .flashImage(path: imagePath), targets: [container.identity],
                                           verify: false, ejectOnSuccess: false, allowVirtualTargets: true),
                                   imagePath: imagePath).events
        guard case .failed(let message)? = events.last else { Issue.record("expected .failed, got \(events)"); return }
        #expect(message.contains("Container"))
        #expect(try RufEtchIntegration.readPrefix(of: stick.physical, 16 << 10) == before)
        #expect(stick.isVolumeMounted)
    }

    @Test func ejectsWhenRequested() throws {
        let disk = try VirtualDisk(megabytes: 16)
        let imagePath = disk.dir.appendingPathComponent("a.img").path
        try Data(repeating: 0xCD, count: 2 << 20).write(to: URL(fileURLWithPath: imagePath))
        let identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        #expect(disk.isImageAttached)
        let events = try runHelper(JobSpec(operation: .flashImage(path: imagePath), targets: [identity], verify: true,
                                           ejectOnSuccess: true, allowVirtualTargets: true), imagePath: imagePath).events
        guard case .done? = events.last else { Issue.record("expected .done, got \(events)"); return }
        #expect(!disk.isImageAttached)
    }

    @Test func cancelStopsWithFailedEvent() throws {
        let disk = try VirtualDisk(megabytes: 64)
        let imagePath = disk.dir.appendingPathComponent("big.img").path
        try patternData(megabytes: 48).write(to: URL(fileURLWithPath: imagePath))
        let identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let (events, _) = try runHelper(JobSpec(operation: .flashImage(path: imagePath), targets: [identity], verify: true,
                                                ejectOnSuccess: false, allowVirtualTargets: true),
                                        imagePath: imagePath, onFirstEvent: { $0.send(.cancel) })
        guard case .failed(let message)? = events.last else { Issue.record("expected .failed, got \(events)"); return }
        #expect(message.contains("Cancelled"))
        #expect(terminalCount(events) == 1)
        #expect(!events.contains { if case .done = $0 { return true } else { return false } })
    }

    @Test func appClosingSocketCancels() throws {
        let disk = try VirtualDisk(megabytes: 64)
        let imagePath = disk.dir.appendingPathComponent("big.img").path
        try patternData(megabytes: 48).write(to: URL(fileURLWithPath: imagePath))
        let identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let started = Date()
        let (_, status) = try runHelper(JobSpec(operation: .flashImage(path: imagePath), targets: [identity], verify: true,
                                                ejectOnSuccess: false, allowVirtualTargets: true),
                                        imagePath: imagePath, closesServer: true, onFirstEvent: { $0.close() })
        #expect(status == 2)
        #expect(Date().timeIntervalSince(started) < 30)
    }
}
