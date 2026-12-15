import Foundation
import Testing
import TestFixtures
@testable import RufEtchCore

/// A directory laid out like a mounted Windows ISO.
func makeWindowsTree(in dir: TestDir, wim: SyntheticWim = .sample(), names: [String: String] = [:]) throws -> URL {
    let root = dir.url.appendingPathComponent("iso")
    func name(_ n: String) -> String { names[n] ?? n }
    for d in ["efi/boot", "sources", "support/empty"] {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true)
    }
    try Data("bootmgr".utf8).write(to: root.appendingPathComponent(name("bootmgr")))
    try Data(repeating: 0xEF, count: 4000).write(to: root.appendingPathComponent("efi/boot/bootx64.efi"))
    try dir.writeRandom("iso/sources/boot.wim", count: 300_000)
    try wim.build().write(to: root.appendingPathComponent("sources").appendingPathComponent(name("install.wim")))
    try Data("setup".utf8).write(to: root.appendingPathComponent("setup.exe"))
    return root
}

@Test func scansTreeSortedWithoutSymlinks() throws {
    let dir = try TestDir()
    let root = try makeWindowsTree(in: dir)
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: URL(fileURLWithPath: "/etc"))
    let tree = try FileTree.scan(root)
    #expect(tree.directories == ["efi", "efi/boot", "sources", "support", "support/empty"])
    #expect(tree.files.map(\.path) == ["bootmgr", "efi/boot/bootx64.efi", "setup.exe", "sources/boot.wim", "sources/install.wim"])
    #expect(tree.files.first { $0.path == "sources/boot.wim" }?.size == 300_000)
}

@Test func inspectsWindows11Media() throws {
    let dir = try TestDir()
    let media = try #require(try WindowsMedia.inspect(root: makeWindowsTree(in: dir)))
    #expect(media.family == .windows11)
    #expect(media.build == 26100)
    #expect(media.architecture == .x64)
    #expect(media.defaultLanguage == "en-US")
    #expect(media.editions == ["Windows 11 Home", "Windows 11 Pro"])
    #expect(media.installImage == "sources/install.wim")
    #expect(media.hasBIOSBoot && media.hasUEFIBoot)
    #expect(!media.needsSplit)
    #expect(media.fitsOnFAT32)
    #expect(media.fileCount == 5)
    #expect(media.displayName == "Windows 11")
}

@Test func inspectsWindows10Arm64AndOddCase() throws {
    let dir = try TestDir()
    let root = try makeWindowsTree(in: dir, wim: .sample(build: 19045, arch: 12),
                                   names: ["bootmgr": "BOOTMGR", "install.wim": "Install.WIM"])
    let media = try #require(try WindowsMedia.inspect(root: root))
    #expect(media.family == .windows10)
    #expect(media.architecture == .arm64)
    #expect(media.installImage == "sources/Install.WIM")
}

@Test func largeInstallWimIsSplitButOtherLargeFilesAreNot() throws {
    let dir = try TestDir()
    let root = try makeWindowsTree(in: dir)
    let wim = try FileHandle(forWritingTo: root.appendingPathComponent("sources/install.wim"))
    try wim.truncate(atOffset: FAT32.maxFileSize + 1)   // sparse; the header and XML stay readable
    try wim.close()
    var media = try #require(try WindowsMedia.inspect(root: root))
    #expect(media.needsSplit)
    #expect(media.fitsOnFAT32)

    FileManager.default.createFile(atPath: root.appendingPathComponent("sources/huge.bin").path, contents: nil)
    let huge = try FileHandle(forWritingTo: root.appendingPathComponent("sources/huge.bin"))
    try huge.truncate(atOffset: FAT32.maxFileSize + 1)
    try huge.close()
    media = try #require(try WindowsMedia.inspect(root: root))
    #expect(media.oversizedFiles == ["sources/huge.bin"])
    #expect(!media.fitsOnFAT32)
}

@Test func nonWindowsTreeIsNil() throws {
    let dir = try TestDir()
    try dir.writeRandom("readme.txt", count: 10)
    #expect(try WindowsMedia.inspect(root: dir.url) == nil)
}

@Test func fatLabels() {
    #expect(FAT32.label(from: "CCCOMA_X64FRE_EN-US_DV9") == "CCCOMA_X64F")
    #expect(FAT32.label(from: "my disk") == "MY_DISK")
    #expect(FAT32.label(from: "") == "WINDOWS")
    #expect(FAT32.label(from: "***") == "WINDOWS")
    #expect(FAT32.label(from: "Win11") == "WIN11")
}

@Test func windowsServerIsNotClientFamily() throws {
    let dir = try TestDir()
    var wim = SyntheticWim.sample(build: 26100)
    wim.images[0].edition = "ServerStandard"
    let media = try #require(try WindowsMedia.inspect(root: makeWindowsTree(in: dir, wim: wim)))
    #expect(media.family == .server)
    #expect(media.displayName == "Windows Server")
}

@Test func alreadySplitMediaIsCopiedAsIs() throws {
    let dir = try TestDir()
    let root = try makeWindowsTree(in: dir, names: ["install.wim": "install.swm"])
    let media = try #require(try WindowsMedia.inspect(root: root))
    #expect(media.installImage == "sources/install.swm")
    #expect(!media.needsSplit)
    #expect(media.fitsOnFAT32)
}

@Test func dualArchitectureMediaThrows() throws {
    let dir = try TestDir()
    let root = try makeWindowsTree(in: dir)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("x64/sources"), withIntermediateDirectories: true)
    try Data("x".utf8).write(to: root.appendingPathComponent("x64/sources/install.esd"))
    #expect(throws: WindowsMediaError.dualArchitecture) { try WindowsMedia.inspect(root: root) }
    #expect(WindowsMediaError.dualArchitecture.description.hasPrefix("Dual-architecture Windows media"))
}

@Test func oversizedEsdIsListed() throws {
    let dir = try TestDir()
    let root = try makeWindowsTree(in: dir, names: ["install.wim": "install.esd"])
    let esd = try FileHandle(forWritingTo: root.appendingPathComponent("sources/install.esd"))
    try esd.truncate(atOffset: FAT32.maxFileSize + 1)
    try esd.close()
    let media = try #require(try WindowsMedia.inspect(root: root))
    #expect(!media.needsSplit)
    #expect(media.oversizedFiles == ["sources/install.esd"])
    #expect(!media.fitsOnFAT32)
}

@Test func unreadableWimFallsBackToLoaderArchitecture() throws {
    let dir = try TestDir()
    let root = try makeWindowsTree(in: dir)
    try Data("garbage".utf8).write(to: root.appendingPathComponent("sources/install.wim"))
    try FileManager.default.removeItem(at: root.appendingPathComponent("efi/boot/bootx64.efi"))
    try Data(repeating: 1, count: 100).write(to: root.appendingPathComponent("efi/boot/bootaa64.efi"))
    let media = try #require(try WindowsMedia.inspect(root: root))
    #expect(media.architecture == .arm64)
    #expect(media.family == .unknown)
    #expect(media.editions.isEmpty)
}

@Test func unreadableDirectoryReportsRelativePath() throws {
    let dir = try TestDir()
    let root = try makeWindowsTree(in: dir)
    let locked = root.appendingPathComponent("support/empty")
    chmod(locked.path, 0)
    defer { chmod(locked.path, 0o755) }
    #expect(throws: ImageError.self) { try FileTree.scan(root) }
    do { _ = try FileTree.scan(root) } catch let error as ImageError {
        #expect(error.description.contains("support/empty"))
    }
}
