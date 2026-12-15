import Foundation
import Testing
@testable import RufEtchCore

@Suite(.serialized)
struct IsoMountTests {
    @Test func mountsReadOnlyAndHiddenThenDetaches() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rf-iso-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let tree = dir.appendingPathComponent("tree/sources")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try Data("payload".utf8).write(to: tree.appendingPathComponent("boot.wim"))
        let iso = dir.appendingPathComponent("t.iso").path
        _ = try shell("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-udf", "-udf-volume-name", "RFISO",
                                           "-o", iso, dir.appendingPathComponent("tree").path])

        let mount = try IsoMount(isoPath: iso)
        #expect(try String(contentsOf: mount.root.appendingPathComponent("sources/boot.wim"), encoding: .utf8) == "payload")
        let mounts = try shell("/sbin/mount", [])
        let line = try #require(mounts.split(separator: "\n").first { $0.contains(mount.root.path) })
        #expect(line.contains("read-only"))
        #expect(line.contains("nobrowse"))
        #expect(isImageAttached(iso))

        mount.detach()
        #expect(!isImageAttached(iso))
        mount.detach()   // second call is a no-op
    }

    private func makeIso(in dir: URL, name: String = "t.iso") throws -> String {
        let tree = dir.appendingPathComponent("tree/sources")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try Data("payload".utf8).write(to: tree.appendingPathComponent("boot.wim"))
        let iso = dir.appendingPathComponent(name).path
        _ = try shell("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-udf", "-udf-volume-name", "RFISO",
                                           "-o", iso, dir.appendingPathComponent("tree").path])
        return iso
    }

    /// By path, not device number: parallel suites may reuse a freed disk number.
    private func isImageAttached(_ path: String) -> Bool {
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return hdiutilInfo().split(separator: "\n")
            .contains { $0.hasPrefix("image-path") && ($0.hasSuffix(path) || $0.hasSuffix(real)) }
    }

    @Test func twoMountsShareTheDeviceUntilTheLastDetach() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rf-iso-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let iso = try makeIso(in: dir)
        let first = try IsoMount(isoPath: iso)
        let second = try IsoMount(isoPath: iso)
        #expect(first.device == second.device)
        first.detach()
        #expect(isImageAttached(iso))
        #expect(FileManager.default.fileExists(atPath: second.root.appendingPathComponent("sources/boot.wim").path))
        second.detach()
        #expect(!isImageAttached(iso))
    }

    @Test func reusesAnAttachmentMadeElsewhereAndLeavesItAttached() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rf-iso-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let iso = try makeIso(in: dir)
        let mountDir = dir.appendingPathComponent("mnt")
        try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)
        let out = try shell("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noverify", "-mountrandom", mountDir.path, iso])
        let outer = try #require(out.split(separator: "\n").compactMap { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).first }
            .first { $0.range(of: #"^/dev/disk\d+$"#, options: .regularExpression) != nil })
        let outerName = String(outer.dropFirst(5))
        defer { _ = try? shell("/usr/bin/hdiutil", ["detach", "-force", "/dev/\(outerName)"]) }

        let mount = try IsoMount(isoPath: iso)
        #expect(mount.device == "/dev/\(outerName)")
        #expect(FileManager.default.fileExists(atPath: mount.root.appendingPathComponent("sources/boot.wim").path))
        mount.detach()
        #expect(isImageAttached(iso))
    }

    @Test func refusesImagesWithoutAnIsoFileSystem() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rf-iso-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // A FAT volume attaches and mounts but is no ISO.
        let base = dir.appendingPathComponent("fat").path
        _ = try shell("/usr/bin/hdiutil", ["create", "-quiet", "-size", "4m", "-fs", "MS-DOS", "-layout", "MBRSPUD", "-o", base])
        let image = base + ".dmg"
        #expect(throws: IsoMountError.self) { try IsoMount(isoPath: image) }
        #expect(!isImageAttached(image))
    }

    @Test func staleAdoptedHandleDoesNotLeakALaterAttachment() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rf-iso-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try makeIso(in: dir.appendingPathComponent("a"))
        let second = try makeIso(in: dir.appendingPathComponent("b"))
        let mountDir = dir.appendingPathComponent("mnt")
        try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)
        let out = try shell("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noverify", "-mountrandom", mountDir.path, first])
        let outer = try #require(out.split(separator: "\n").compactMap { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).first }
            .first { $0.range(of: #"^/dev/disk\d+$"#, options: .regularExpression) != nil })
        let adopted = try IsoMount(isoPath: first)
        _ = try shell("/usr/bin/hdiutil", ["detach", "-force", String(outer)])   // gone behind our back

        let later = try IsoMount(isoPath: second)   // may well get the same disk number
        #expect(adopted.detach())
        #expect(isImageAttached(second))
        later.detach()
        #expect(!isImageAttached(second))
    }

    @Test func diskImagesFindsAnAttachedImageByItsPath() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rf-iso-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let iso = try makeIso(in: dir)
        defer { detachIfAttached(imagePath: iso) }
        #expect(try DiskImages.device(ofImage: iso) == nil)
        let mount = try IsoMount(isoPath: iso)
        #expect(try DiskImages.device(ofImage: iso) == mount.device)
        let link = dir.appendingPathComponent("link.iso").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: iso)
        #expect(try DiskImages.device(ofImage: link) == mount.device)
        #expect(mount.detach())
        #expect(try DiskImages.device(ofImage: iso) == nil)
    }

    @Test func staleOwnedHandleDoesNotDetachALaterAttachment() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rf-iso-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try makeIso(in: dir.appendingPathComponent("a"))
        let second = try makeIso(in: dir.appendingPathComponent("b"))
        defer { detachIfAttached(imagePath: first); detachIfAttached(imagePath: second) }
        let owned = try IsoMount(isoPath: first)
        detachIfAttached(imagePath: first)   // gone behind our back
        #expect(!isImageAttached(first))

        let later = try IsoMount(isoPath: second)   // may well get the same disk number
        #expect(owned.detach())
        #expect(isImageAttached(second))
        #expect(later.detach())
        #expect(!isImageAttached(second))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["RUFETCH_REAL_ISO"] != nil))
    func realWindowsIso() throws {
        let path = try #require(ProcessInfo.processInfo.environment["RUFETCH_REAL_ISO"])
        #expect(try #require(try IsoImage.inspect(path: path)).hasUDF)
        let mount = try IsoMount(isoPath: path)
        defer { mount.detach() }
        let media = try #require(try WindowsMedia.inspect(root: mount.root))
        #expect(media.family == .windows11)
        #expect(media.architecture == .x64)
        #expect(media.needsSplit)
        #expect(media.fitsOnFAT32)
        #expect(!media.editions.isEmpty)
        let parts = WimSplitter.plan(try WimFile(path: mount.root.appendingPathComponent(media.installImage).path).blobTable(),
                                     maxPartSize: WimSplitter.defaultPartSize)
        #expect(parts.count >= 2)
    }
}
