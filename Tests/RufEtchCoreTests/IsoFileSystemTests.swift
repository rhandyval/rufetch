import Foundation
import Testing
import TestFixtures
@testable import RufEtchCore

private func liveIso() -> SyntheticIso {
    SyntheticIso(label: "TEST LIVE 1.0", entries: [
        ("EFI/BOOT/BOOTX64.EFI", .file(Data(repeating: 0xEF, count: 5000))),
        ("boot/grub/grub.cfg", .file(Data("linux /casper/vmlinuz --- quiet\n".utf8))),
        ("casper/filesystem.squashfs", .split([Data(repeating: 1, count: 4096), Data(repeating: 2, count: 3000)])),
        ("casper/empty", .file(Data())),
        ("pool/main/a.deb", .file(Data("deb".utf8))),
        ("firmware/a.deb", .symlink("../pool/main/a.deb", inContinuationArea: true)),
        ("firmware/b.deb", .symlink("../pool/main/a.deb")),
        ("ubuntu", .symlink(".")),
        ("dangling", .symlink("nowhere")),
        ("escape", .symlink("../../etc/passwd")),
        ("abs", .symlink("/boot/grub/grub.cfg")),
        ("Mixed Case Name.txt", .file(Data("x".utf8))),
    ])
}

private func write(_ iso: SyntheticIso, in dir: TestDir, name: String = "test.iso") throws -> String {
    let path = dir.path(name)
    try iso.build().write(to: URL(fileURLWithPath: path))
    return path
}

@Test func readsRockRidgeNamesAndSplitFiles() throws {
    let dir = try TestDir()
    let fs = try IsoFileSystem(path: try write(liveIso(), in: dir))
    #expect(fs.naming == .rockRidge)
    #expect(fs.volumeLabel == "TEST LIVE 1.0")
    #expect(fs.tree.directories == ["EFI", "EFI/BOOT", "boot", "boot/grub", "casper", "firmware", "pool", "pool/main"])
    #expect(fs.tree.files.map(\.path) == ["EFI/BOOT/BOOTX64.EFI", "Mixed Case Name.txt", "abs", "boot/grub/grub.cfg",
                                          "casper/empty", "casper/filesystem.squashfs", "firmware/a.deb",
                                          "firmware/b.deb", "pool/main/a.deb"])
    #expect(fs.file("efi/boot/bootx64.efi")?.size == 5000)
    #expect(try fs.contents("casper/filesystem.squashfs")
            == Data(repeating: 1, count: 4096) + Data(repeating: 2, count: 3000))
    #expect(try fs.contents("casper/empty").isEmpty)
}

@Test func copiesFileLinksAndSkipsTheRest() throws {
    let dir = try TestDir()
    let fs = try IsoFileSystem(path: try write(liveIso(), in: dir))
    #expect(try fs.contents("firmware/a.deb") == Data("deb".utf8))   // its SL record is in a continuation area
    #expect(try fs.contents("firmware/b.deb") == Data("deb".utf8))
    #expect(try fs.contents("abs") == Data("linux /casper/vmlinuz --- quiet\n".utf8))
    #expect(fs.skippedLinks == ["dangling", "escape", "ubuntu"])
}

@Test func plainIso9660NamesAreLowerCase() throws {
    let dir = try TestDir()
    var iso = SyntheticIso(label: "PLAIN", entries: [("EFI/BOOT/BOOTX64.EFI", .file(Data(repeating: 1, count: 3000))),
                                                     ("readme.txt", .file(Data("hi".utf8)))])
    iso.rockRidge = false
    let fs = try IsoFileSystem(path: try write(iso, in: dir))
    #expect(fs.naming == .plain)
    #expect(fs.tree.files.map(\.path) == ["efi/boot/bootx64.efi", "readme.txt"])
}

@Test func usesJolietNamesWhenRockRidgeHasNone() throws {
    let dir = try TestDir()
    let tree = dir.url.appendingPathComponent("tree")
    try FileManager.default.createDirectory(at: tree.appendingPathComponent("boot/grub"), withIntermediateDirectories: true)
    try Data("menu".utf8).write(to: tree.appendingPathComponent("boot/grub/grub.cfg"))
    try Data("long".utf8).write(to: tree.appendingPathComponent("LongFileName-with.many.dots.txt"))
    let path = dir.path("joliet.iso")
    try run("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-joliet", "-o", path, tree.path])
    let fs = try IsoFileSystem(path: path)
    #expect(fs.naming == .joliet)
    #expect(fs.tree.files.map(\.path) == ["LongFileName-with.many.dots.txt", "boot/grub/grub.cfg"])
    #expect(try fs.contents("LongFileName-with.many.dots.txt") == Data("long".utf8))
}

@Test func refusesDamagedAndNonIsoImages() throws {
    let dir = try TestDir()
    var data = try Data(contentsOf: URL(fileURLWithPath: try write(liveIso(), in: dir)))
    data.removeLast(2048)   // the last file's block
    try data.write(to: URL(fileURLWithPath: dir.path("cut.iso")))
    let cut = try IsoFileSystem(path: dir.path("cut.iso"))
    #expect(throws: IsoFileSystemError.damaged("a file extends past the end of the image")) {
        _ = try cut.contents("Mixed Case Name.txt")
    }
    try Data(count: 64 << 10).write(to: URL(fileURLWithPath: dir.path("zeros.iso")))
    #expect(throws: IsoFileSystemError.notIso9660) { try IsoFileSystem(path: dir.path("zeros.iso")) }
}

@Test func refusesADirectoryLoop() throws {
    let dir = try TestDir()
    var bytes = [UInt8](SyntheticIso(label: "LOOP", entries: [("a/file", .file(Data("x".utf8)))]).build())
    // Point directory "a" back at the root directory, which SyntheticIso puts in block 18.
    var offset = 18 * 2048
    while bytes[offset] != 0 {
        if bytes[offset + 32] == 1, bytes[offset + 33] == UInt8(ascii: "A") {
            bytes.replaceSubrange((offset + 2)..<(offset + 10), with: [18, 0, 0, 0, 0, 0, 0, 18])
        }
        offset += Int(bytes[offset])
    }
    let path = dir.path("loop.iso")
    try Data(bytes).write(to: URL(fileURLWithPath: path))
    #expect(throws: IsoFileSystemError.damaged("directory loop at a")) { try IsoFileSystem(path: path) }
}

@Test func refusesNamesWithANulByte() throws {
    // C path functions stop at NUL, so "..\0x" would become "..".
    let dir = try TestDir()
    let iso = SyntheticIso(label: "NUL", entries: [("..\u{0}x", .file(Data("x".utf8)))])
    #expect(throws: IsoFileSystemError.damaged("file name with a NUL byte")) {
        try IsoFileSystem(path: try write(iso, in: dir))
    }
}

@Test func capsWhatTheWholeWalkReads() throws {
    let dir = try TestDir()
    let path = try write(liveIso(), in: dir)
    #expect(throws: IsoFileSystemError.tooLarge("Rock Ridge continuation areas")) {
        try IsoFileSystem(path: path, totalDirectoryBytes: IsoFileSystem.maxTotalDirectoryBytes, totalContinuationBytes: 1)
    }
    #expect(throws: IsoFileSystemError.tooLarge("directories")) {
        try IsoFileSystem(path: path, totalDirectoryBytes: 4096,
                          totalContinuationBytes: IsoFileSystem.maxTotalContinuationBytes)
    }
}
