import Foundation
import Testing
import TestFixtures
@testable import RufEtchCore

@Test func readsHeaderTableAndImages() throws {
    let dir = try TestDir()
    let path = dir.path("install.wim")
    try SyntheticWim.sample().build().write(to: URL(fileURLWithPath: path))

    let wim = try WimFile(path: path)
    #expect(wim.header.partNumber == 1)
    #expect(wim.header.totalParts == 1)
    #expect(wim.header.imageCount == 2)
    #expect(wim.header.flags == 0x40082)

    let entries = try wim.blobTable()
    #expect(entries.count == 12)
    #expect(entries.filter(\.isMetadata).count == 2)
    #expect(entries.first?.isMetadata == true)

    let images = try wim.images()
    #expect(images.map(\.name) == ["Windows 11 Home", "Windows 11 Pro"])
    #expect(images.map(\.index) == [1, 2])
    #expect(images[0].build == 26100)
    #expect(images[0].architecture == 9)
    #expect(images[0].majorVersion == 10)
    #expect(images[0].defaultLanguage == "en-US")
    #expect(images[0].editionID == "Professional")
}

@Test func resourceHeaderRoundTrips() {
    let header = WimResourceHeader(storedSize: 0x00AB_CDEF_0123_4567, flags: 0x04, offset: 9, originalSize: 10)
    var bytes = [UInt8](repeating: 0xFF, count: 24)
    header.write(into: &bytes, at: 0)
    #expect(WimResourceHeader(bytes, at: 0) == header)
}

@Test func rejectsNonWimAndTruncatedWim() throws {
    let dir = try TestDir()
    try dir.writeRandom("junk.wim", count: 4096)
    #expect(throws: WimError.notAWim) { try WimFile(path: dir.path("junk.wim")) }

    let full = SyntheticWim.sample().build()
    try full.prefix(full.count - 100).write(to: URL(fileURLWithPath: dir.path("short.wim")))
    let short = try WimFile(path: dir.path("short.wim"))
    #expect(throws: WimError.corrupt("data beyond the end of the file")) { try short.xmlData() }
}

@Test(.enabled(if: hasWimlib)) func readsWimlibCapturedImage() throws {
    let dir = try TestDir()
    let tree = dir.url.appendingPathComponent("tree")
    try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
    try dir.writeRandom("tree/a.bin", count: 100_000)
    try run(wimlibPath, ["capture", tree.path, dir.path("t.wim"), "First Image", "--compress=LZX"])
    let images = try WimFile(path: dir.path("t.wim")).images()
    #expect(images.map(\.name) == ["First Image"])
    #expect(try WimFile(path: dir.path("t.wim")).blobTable().contains { !$0.isMetadata })
}

@Test func rejectsCompressedBlobTable() throws {
    let dir = try TestDir()
    var bytes = [UInt8](SyntheticWim.sample().build())
    bytes[48 + 7] |= 0x04
    try Data(bytes).write(to: URL(fileURLWithPath: dir.path("c.wim")))
    #expect(throws: WimError.unsupported("compressed blob table")) { try WimFile(path: dir.path("c.wim")).blobTable() }
}

private func utf16(_ text: String) -> [UInt8] {
    [0xFF, 0xFE] + text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
}

@Test func xmlEntityBombIsRejectedQuickly() {
    var xml = "<?xml version=\"1.0\"?><!DOCTYPE WIM [<!ENTITY a0 \"lol\">"
    for i in 1...9 { xml += "<!ENTITY a\(i) \"" + String(repeating: "&a\(i - 1);", count: 10) + "\">" }
    xml += "]><WIM><IMAGE INDEX=\"1\"><NAME>&a9;</NAME></IMAGE></WIM>"
    #expect(throws: WimError.corrupt("unreadable XML description")) { try WimFile.parseImages(xml: utf16(xml)) }
}

@Test func deeplyNestedXMLIsRejectedWithoutCrashing() {
    let xml = "<WIM>" + String(repeating: "<a>", count: 5000) + String(repeating: "</a>", count: 5000) + "</WIM>"
    nonisolated(unsafe) var failed = false
    let done = DispatchSemaphore(value: 0)
    // A real worker thread, with its small stack.
    DispatchQueue.global().async {
        do { _ = try WimFile.parseImages(xml: utf16(xml)) } catch { failed = error as? WimError == .corrupt("unreadable XML description") }
        done.signal()
    }
    done.wait()
    #expect(failed)
}

@Test func combiningMarkFloodIsRejectedQuickly() {
    let xml = "<WIM><IMAGE INDEX=\"1\"><NAME>a" + String(repeating: "\u{301}", count: 1_000_000) + "</NAME></IMAGE></WIM>"
    let start = Date()
    #expect(throws: WimError.corrupt("unreadable XML description")) { try WimFile.parseImages(xml: utf16(xml)) }
    #expect(Date().timeIntervalSince(start) < 5)
}

@Test func xmlTextIsCapped() {
    let xml = "<WIM><IMAGE INDEX=\"1\"><NAME>" + String(repeating: "x", count: 10_000) + "</NAME></IMAGE></WIM>"
    #expect(throws: WimError.corrupt("unreadable XML description")) { try WimFile.parseImages(xml: utf16(xml)) }
}

@Test func xmlFallsBackToDisplayName() throws {
    let xml = "<WIM><IMAGE INDEX=\"3\"><DISPLAYNAME>Shown</DISPLAYNAME><WINDOWS><ARCH>12</ARCH></WINDOWS></IMAGE></WIM>"
    let images = try WimFile.parseImages(xml: utf16(xml))
    #expect(images == [WimImageInfo(index: 3, name: "Shown", architecture: 12)])
}
