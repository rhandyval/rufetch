import Foundation
import Testing
import TestFixtures
@testable import RufEtchCore

private func emptyVolume(in dir: TestDir) throws -> URL {
    let volume = dir.url.appendingPathComponent("volume")
    try FileManager.default.createDirectory(at: volume, withIntermediateDirectories: true)
    return volume
}

@Test func copiesTreeSplitsWimAndAddsAnswerFile() throws {
    let dir = try TestDir()
    let source = try makeWindowsTree(in: dir)
    let volume = try emptyVolume(in: dir)
    var phases: [FlashPhase] = []
    let writer = MediaWriter(isCancelled: { false }, onProgress: { phases.append($0.phase) })
    // 250 KB parts: 2 KB of metadata + 4 × 50 KB, then 4 × 50 KB, then 2 × 50 KB.
    let plan = CopyPlan(sourceRoot: source, installImage: "sources/install.wim", splitInstallImage: true,
                        partSize: 250_000, extraFiles: ["autounattend.xml": Data("<unattend/>".utf8)])
    let written = try writer.write(plan, to: volume)

    for path in ["bootmgr", "efi/boot/bootx64.efi", "setup.exe", "sources/boot.wim"] {
        #expect(try Data(contentsOf: volume.appendingPathComponent(path)) == Data(contentsOf: source.appendingPathComponent(path)))
    }
    #expect(FileManager.default.fileExists(atPath: volume.appendingPathComponent("support/empty").path))
    #expect(!FileManager.default.fileExists(atPath: volume.appendingPathComponent("sources/install.wim").path))
    #expect(try String(contentsOf: volume.appendingPathComponent("autounattend.xml"), encoding: .utf8) == "<unattend/>")
    #expect(written.map(\.path).filter { $0.hasSuffix(".swm") }
            == ["sources/install.swm", "sources/install2.swm", "sources/install3.swm"])
    #expect(try WimFile(path: volume.appendingPathComponent("sources/install.swm").path).header.totalParts == 3)
    #expect(written.count == 4 + 3 + 1)

    try writer.verify(written, in: volume)
    #expect(phases.contains(.copying))
    #expect(phases.last == .verifying)
    withExtendedLifetime(dir) {}
}

@Test func copiesWimWholeWhenNotSplitting() throws {
    let dir = try TestDir()
    let source = try makeWindowsTree(in: dir)
    let volume = try emptyVolume(in: dir)
    let writer = MediaWriter(isCancelled: { false }, onProgress: { _ in })
    let written = try writer.write(CopyPlan(sourceRoot: source, installImage: "sources/install.wim",
                                            splitInstallImage: false), to: volume)
    #expect(written.contains { $0.path == "sources/install.wim" })
    #expect(try Data(contentsOf: volume.appendingPathComponent("sources/install.wim"))
            == Data(contentsOf: source.appendingPathComponent("sources/install.wim")))
    withExtendedLifetime(dir) {}
}

@Test func verifyCatchesCorruption() throws {
    let dir = try TestDir()
    let source = try makeWindowsTree(in: dir)
    let volume = try emptyVolume(in: dir)
    let writer = MediaWriter(isCancelled: { false }, onProgress: { _ in })
    let written = try writer.write(CopyPlan(sourceRoot: source, installImage: "sources/install.wim",
                                            splitInstallImage: false), to: volume)
    let target = volume.appendingPathComponent("sources/boot.wim")
    var data = try Data(contentsOf: target)
    data[1000] ^= 0xFF
    try data.write(to: target)
    #expect(throws: MediaWriteError.mismatch("sources/boot.wim")) { try writer.verify(written, in: volume) }
    withExtendedLifetime(dir) {}
}

@Test func answerFileReplacesOneFromTheIso() throws {
    let dir = try TestDir()
    let source = try makeWindowsTree(in: dir)
    try Data("old".utf8).write(to: source.appendingPathComponent("autounattend.xml"))
    let volume = try emptyVolume(in: dir)
    let writer = MediaWriter(isCancelled: { false }, onProgress: { _ in })
    _ = try writer.write(CopyPlan(sourceRoot: source, installImage: "sources/install.wim", splitInstallImage: false,
                                  extraFiles: ["autounattend.xml": Data("new".utf8)]), to: volume)
    #expect(try String(contentsOf: volume.appendingPathComponent("autounattend.xml"), encoding: .utf8) == "new")
    withExtendedLifetime(dir) {}
}

@Test func cancelStopsCopying() throws {
    let dir = try TestDir()
    let source = try makeWindowsTree(in: dir)
    let volume = try emptyVolume(in: dir)
    let writer = MediaWriter(isCancelled: { true }, onProgress: { _ in })
    #expect(throws: FlashError.cancelled) {
        try writer.write(CopyPlan(sourceRoot: source, installImage: "sources/install.wim",
                                  splitInstallImage: true), to: volume)
    }
    withExtendedLifetime(dir) {}
}

@Test func verifyBlamesTheDriveNotTheImageWhenAFileCannotBeRead() throws {
    let dir = try TestDir()
    let source = try makeWindowsTree(in: dir)
    let volume = try emptyVolume(in: dir)
    let writer = MediaWriter(isCancelled: { false }, onProgress: { _ in })
    let written = try writer.write(CopyPlan(sourceRoot: source, installImage: "sources/install.wim",
                                            splitInstallImage: false), to: volume)
    try FileManager.default.removeItem(at: volume.appendingPathComponent("sources/boot.wim"))
    do {
        try writer.verify(written, in: volume)
        Issue.record("verify should have thrown")
    } catch let error as MediaWriteError {
        guard case .readBack(let path, _) = error else { Issue.record("wrong error \(error)"); return }
        #expect(path == "sources/boot.wim")
        #expect(!error.description.contains(volume.path))
        #expect(error.description.hasPrefix("Cannot read sources/boot.wim back from the drive ("))
        #expect(error.description.hasSuffix("The drive may be faulty."))
    }
    withExtendedLifetime(dir) {}
}

@Test func answerFileReplacesOneWithDifferentCase() throws {
    let dir = try TestDir()
    let source = try makeWindowsTree(in: dir)
    try Data("old".utf8).write(to: source.appendingPathComponent("AUTOUNATTEND.XML"))
    let volume = try emptyVolume(in: dir)
    let writer = MediaWriter(isCancelled: { false }, onProgress: { _ in })
    let written = try writer.write(CopyPlan(sourceRoot: source, installImage: "sources/install.wim",
                                            splitInstallImage: false,
                                            extraFiles: ["autounattend.xml": Data("new".utf8)]), to: volume)
    #expect(written.filter { $0.path.lowercased() == "autounattend.xml" }.count == 1)
    let names = try FileManager.default.contentsOfDirectory(atPath: volume.path).filter { $0.lowercased() == "autounattend.xml" }
    #expect(names.count == 1)
    #expect(try String(contentsOf: volume.appendingPathComponent("autounattend.xml"), encoding: .utf8) == "new")
    withExtendedLifetime(dir) {}
}

@Test func cancelDuringTheSplitStops() throws {
    let dir = try TestDir()
    let source = try makeWindowsTree(in: dir)
    let volume = try emptyVolume(in: dir)
    let firstPart = volume.appendingPathComponent("sources/install.swm").path
    // Turns true once the splitter has started writing the first part.
    let writer = MediaWriter(isCancelled: { FileManager.default.fileExists(atPath: firstPart) }, onProgress: { _ in })
    #expect(throws: FlashError.cancelled) {
        try writer.write(CopyPlan(sourceRoot: source, installImage: "sources/install.wim",
                                  splitInstallImage: true, partSize: 250_000), to: volume)
    }
    withExtendedLifetime(dir) {}
}

@Test func copiesFilesStraightFromAnIsoImage() throws {
    let dir = try TestDir()
    let isoPath = dir.path("live.iso")
    try SyntheticIso(label: "LIVE", entries: [
        ("EFI/BOOT/BOOTX64.EFI", .file(Data(repeating: 0xEF, count: 5000))),
        ("live/filesystem.squashfs", .split([Data(repeating: 1, count: 4096), Data(repeating: 2, count: 100)])),
        ("pool/a.deb", .file(Data("deb".utf8))),
        ("firmware/a.deb", .symlink("../pool/a.deb", inContinuationArea: true)),
        ("debian", .symlink(".")),
        ("boot/grub/grub.cfg", .file(Data("old".utf8))),
    ]).build().write(to: URL(fileURLWithPath: isoPath))
    let volume = try emptyVolume(in: dir)
    let writer = MediaWriter(isCancelled: { false }, onProgress: { _ in })
    let written = try writer.write(CopyPlan(source: try IsoFileSystem(path: isoPath),
                                            extraFiles: ["boot/grub/grub.cfg": Data("new".utf8)]), to: volume)
    #expect(try Data(contentsOf: volume.appendingPathComponent("live/filesystem.squashfs"))
            == Data(repeating: 1, count: 4096) + Data(repeating: 2, count: 100))
    #expect(try String(contentsOf: volume.appendingPathComponent("firmware/a.deb"), encoding: .utf8) == "deb")
    #expect(try String(contentsOf: volume.appendingPathComponent("boot/grub/grub.cfg"), encoding: .utf8) == "new")
    #expect(!FileManager.default.fileExists(atPath: volume.appendingPathComponent("debian").path))
    #expect(written.count == 5)
    try writer.verify(written, in: volume)
    withExtendedLifetime(dir) {}
}

@Test func refusesFilesFAT32CannotHold() throws {
    let dir = try TestDir()
    let source = dir.url.appendingPathComponent("src")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    let big = source.appendingPathComponent("big.squashfs")
    FileManager.default.createFile(atPath: big.path, contents: nil)
    let handle = try FileHandle(forWritingTo: big)
    try handle.truncate(atOffset: FAT32.maxFileSize + 1)   // sparse: no real 4 GB of data
    try handle.close()
    let volume = try emptyVolume(in: dir)
    let writer = MediaWriter(isCancelled: { false }, onProgress: { _ in })
    #expect(throws: MediaWriteError.tooLargeForFAT32("big.squashfs")) {
        try writer.write(CopyPlan(source: DirectorySource(root: source)), to: volume)
    }
    withExtendedLifetime(dir) {}
}
