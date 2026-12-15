import Foundation
import Testing
@testable import RufEtchCore

@Test func mke2fsIsTheVendoredVersion() throws {
    #expect(try shell(mke2fsPath, ["-V"]).contains("mke2fs 1.47.4"))
    #expect(try shell(e2fsckPath, ["-V"]).contains("e2fsck 1.47.4"))
}

@Test func mke2fsMakesAnExt4ThatE2fsckAccepts() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rf-e2fs-\(UUID().uuidString)")
    let root = dir.appendingPathComponent("root")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data("/ union\n".utf8).write(to: root.appendingPathComponent("persistence.conf"))
    let image = dir.appendingPathComponent("ext4.img")
    FileManager.default.createFile(atPath: image.path, contents: nil)
    let handle = try FileHandle(forWritingTo: image)
    try handle.truncate(atOffset: 300 << 20)
    try handle.close()

    _ = try shell("/usr/bin/env", ["MKE2FS_CONFIG=/var/empty/none", mke2fsPath, "-q", "-F", "-t", "ext4",
                                   "-T", "default", "-L", "persistence", "-d", root.path, image.path])
    #expect(try shell(e2fsckPath, ["-fn", image.path]).contains("persistence: "))
    let ext4 = try Ext4Peek(path: image.path)
    #expect(ext4.label == "persistence")
    #expect(ext4.blockSize == 4096)
    #expect(try ext4.file("persistence.conf") == Data("/ union\n".utf8))
    #expect(try ext4.file("missing") == nil)
}
