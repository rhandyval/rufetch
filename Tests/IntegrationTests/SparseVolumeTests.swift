import Foundation
import Testing
@testable import RufEtchCore

@Test func extentsSkipHolesAndOnlyDataIsCopied() throws {
    let dir = try PrivateDirectory(prefix: "rf-sparse-test")
    let volume = try SparseVolume(path: dir.url.appendingPathComponent("v.img").path, size: 64 << 20)
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: volume.path))
    try handle.write(contentsOf: Data([1]))
    try handle.seek(toOffset: 32 << 20)
    try handle.write(contentsOf: Data(repeating: 2, count: 5000))
    try handle.close()

    let extents = try volume.extents()
    #expect(extents.count == 2)
    #expect(extents[0].lowerBound == 0)
    #expect(extents[1].contains(32 << 20) && extents[1].contains((32 << 20) + 4999))
    #expect(extents.allSatisfy { $0.lowerBound % 4096 == 0 && $0.upperBound % 4096 == 0 })
    #expect(extents.reduce(0) { $0 + $1.count } <= 1 << 20)

    let target = dir.url.appendingPathComponent("target.img").path
    FileManager.default.createFile(atPath: target, contents: Data(repeating: 0xFF, count: 66 << 20))
    let device = try FileBlockDevice(path: target)
    try volume.write(try volume.checkedExtents(), to: device, at: 1 << 20, isCancelled: { false })
    let written = try Data(contentsOf: URL(fileURLWithPath: target))
    #expect(written[1 << 20] == 1 && written[(1 << 20) + 1] == 0)   // a whole 4 KiB block, zeros included
    #expect(written[33 << 20] == 2 && written[(33 << 20) + 4999] == 2)
    #expect(written[2 << 20] == 0xFF)   // holes are not written
}

@Test func checkedExtentsRefuseMoreDataThanTheLimit() throws {
    let dir = try PrivateDirectory(prefix: "rf-sparse-test")
    let volume = try SparseVolume(path: dir.url.appendingPathComponent("v.img").path, size: 64 << 20)
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: volume.path))
    try handle.seek(toOffset: 16 << 20)
    try handle.write(contentsOf: Data(repeating: 3, count: 3 * 4096))
    try handle.close()

    // APFS settles a new file's allocation late; the bounds leave it room.
    let extents = try volume.checkedExtents(limit: 1 << 20)
    #expect(extents.contains { $0.contains(16 << 20) && $0.contains((16 << 20) + 3 * 4096 - 1) })
    #expect(try !volume.checkedExtents().isEmpty)
    #expect(throws: SparseVolumeError.self) { try volume.checkedExtents(limit: 2 * 4096) }
}

@Test func ext4VolumeIsSmallAndChecksClean() throws {
    let dir = try PrivateDirectory(prefix: "rf-sparse-test")
    let volume = try SparseVolume.ext4(size: 1 << 30, label: "persistence",
                                       rootFiles: ["persistence.conf": Data("/ union\n".utf8)],
                                       mke2fs: mke2fsPath, in: dir.url)
    #expect(try volume.extents().reduce(0) { $0 + $1.count } < 64 << 20)   // journal and tables only
    #expect(try shell(e2fsckPath, ["-fn", volume.path]).contains("persistence: "))
    let ext4 = try Ext4Peek(path: volume.path)
    #expect(ext4.label == "persistence")
    #expect(ext4.blockSize == 4096)
    #expect(ext4.compatFeatures & 0x1000 == 0)     // no orphan_file
    #expect(ext4.incompatFeatures & 0x2000 == 0)   // no metadata_csum_seed
    #expect(try ext4.file("persistence.conf") == Data("/ union\n".utf8))
}

@Test func ext4NeedsTheBundledTool() throws {
    let dir = try PrivateDirectory(prefix: "rf-sparse-test")
    #expect(throws: SparseVolumeError.missingTool("/nonexistent/mke2fs")) {
        try SparseVolume.ext4(size: 1 << 30, label: "casper-rw", rootFiles: [:], mke2fs: "/nonexistent/mke2fs", in: dir.url)
    }
}

@Test func exfatVolumeIsMadeOnAnImageThatIsDetachedAfterwards() throws {
    let dir = try PrivateDirectory(prefix: "rf-sparse-test")
    var attached: String?
    let volume = try SparseVolume.exFAT(size: 512 << 20, sectorSize: 512, label: "RF Data", in: dir.url) { attached = $0 }
    #expect(attached?.hasPrefix("disk") == true)
    #expect(currentDevEntry(ofImage: volume.path) == nil)
    #expect(try volume.extents().reduce(0) { $0 + $1.count } < 16 << 20)

    let out = try shell("/usr/bin/hdiutil", ["attach", "-readonly", "-imagekey", "diskimage-class=CRawDiskImage",
                                             "-nomount", "-noverify", volume.path])
    let device = String(out.split(whereSeparator: { $0 == " " || $0 == "\t" }).first!)
    defer { _ = try? shell("/usr/bin/hdiutil", ["detach", device]) }
    let check = try shell("/sbin/fsck_exfat", ["-n", device.replacingOccurrences(of: "/dev/", with: "/dev/r")])
    #expect(check.contains("Volume name is RF Data"))
    #expect(check.contains("appears to be OK"))
}
