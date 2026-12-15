import CryptoKit
import Foundation
import Testing
import TestFixtures
@testable import RufEtchCore

private func entry(_ size: UInt64, offset: UInt64, metadata: Bool = false) -> WimBlobEntry {
    var bytes = [UInt8](repeating: 0, count: 50)
    WimResourceHeader(storedSize: size, flags: metadata ? 0x02 : 0, offset: offset, originalSize: size)
        .write(into: &bytes, at: 0)
    return WimBlobEntry(bytes, at: 0)
}

@Test func partNamesFollowWimlib() {
    #expect(WimSplitter.partName(base: "install.swm", part: 1) == "install.swm")
    #expect(WimSplitter.partName(base: "install.swm", part: 2) == "install2.swm")
    #expect(WimSplitter.partName(base: "install.swm", part: 10) == "install10.swm")
}

@Test func planPutsMetadataFirstAndStartsPartsLikeWimlib() {
    let meta = entry(100, offset: 5000, metadata: true)
    let b1 = entry(300, offset: 208), b2 = entry(300, offset: 508), b3 = entry(300, offset: 808)
    let huge = entry(5000, offset: 1108)
    // 100 + 300 = 400; + 300 = 700 >= 700 starts part 2; 300 + 300 = 600 stays; + 5000 starts part 3.
    let parts = WimSplitter.plan([b3, meta, b1, huge, b2], maxPartSize: 700)
    #expect(parts == [[meta, b1], [b2, b3], [huge]])
}

@Test func splitProducesConsistentParts() throws {
    let dir = try TestDir()
    let source = dir.path("install.wim")
    let original = SyntheticWim.sample().build()
    try original.write(to: URL(fileURLWithPath: source))
    let out = dir.url.appendingPathComponent("out")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

    var progress: [WimSplitProgress] = []
    let written = try WimSplitter.split(source: source, into: out, reportedDirectory: "sources",
                                        maxPartSize: 120_000, onProgress: { progress.append($0) })

    let wim = try WimFile(path: source)
    let originalEntries = try wim.blobTable()
    #expect(written.map(\.path) == ["sources/install.swm", "sources/install2.swm", "sources/install3.swm",
                                    "sources/install4.swm", "sources/install5.swm"])
    var seen: [[UInt8]] = []
    var guids = Set<[UInt8]>()
    for (i, file) in written.enumerated() {
        let url = out.appendingPathComponent((file.path as NSString).lastPathComponent)
        let data = try Data(contentsOf: url)
        #expect(UInt64(data.count) == file.size)
        #expect(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == file.sha256)
        let part = try WimFile(path: url.path)
        #expect(part.header.partNumber == UInt16(i + 1))
        #expect(part.header.totalParts == 5)
        #expect(part.header.flags == 0x40082 | WimHeader.flagSpanned)
        #expect(try part.xmlData() == wim.xmlData())
        guids.insert(part.header.guid)
        let entries = try part.blobTable()
        #expect(entries.allSatisfy { $0.partNumber == UInt16(i + 1) })
        if i == 0 {
            #expect(entries.prefix(2).allSatisfy { $0.isMetadata })
        } else {
            #expect(!entries.contains { $0.isMetadata })
        }
        for e in entries {
            let copied = try part.read(at: e.resource.offset, count: Int(e.resource.storedSize))
            let originalEntry = try #require(originalEntries.first { $0.hash == e.hash })
            #expect(copied == (try wim.read(at: originalEntry.resource.offset, count: Int(originalEntry.resource.storedSize))))
            seen.append(e.hash)
        }
    }
    #expect(guids.count == 1)
    #expect(guids.first != wim.header.guid)
    #expect(Set(seen) == Set(originalEntries.map(\.hash)))
    #expect(seen.count == originalEntries.count)
    #expect(!progress.isEmpty)
    #expect(progress.last?.bytesDone == progress.last?.bytesTotal)
    #expect(progress.last?.bytesTotal == originalEntries.reduce(0) { $0 + $1.resource.storedSize })
}

@Test func splitRefusesSplitInputAndHonoursCancel() throws {
    let dir = try TestDir()
    let source = dir.path("install.wim")
    try SyntheticWim.sample().build().write(to: URL(fileURLWithPath: source))
    let out = dir.url
    let parts = try WimSplitter.split(source: source, into: out, maxPartSize: 120_000)
    #expect(throws: WimError.unsupported("the image is already split")) {
        try WimSplitter.split(source: out.appendingPathComponent((parts[0].path as NSString).lastPathComponent).path,
                              into: out, baseName: "again.swm")
    }
    #expect(throws: FlashError.cancelled) {
        try WimSplitter.split(source: source, into: out, baseName: "cancelled.swm", isCancelled: { true })
    }
}

/// The strongest check: our parts must be byte-identical to wimlib's, apart from the random GUID.
@Test(.enabled(if: hasWimlib)) func splitMatchesWimlibByteForByte() throws {
    let dir = try TestDir()
    let tree = dir.url.appendingPathComponent("tree/sub")
    try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
    for i in 1...6 { try dir.writeRandom("tree/f\(i).bin", count: i * 700_000, seed: UInt64(i)) }
    try Data(String(repeating: "hello windows\n", count: 200_000).utf8).write(to: tree.appendingPathComponent("text.txt"))
    try run(wimlibPath, ["capture", dir.path("tree"), dir.path("t.wim"), "One", "--compress=LZX"])
    try run(wimlibPath, ["append", dir.path("tree"), dir.path("t.wim"), "Two"])
    let theirs = dir.url.appendingPathComponent("theirs"), ours = dir.url.appendingPathComponent("ours")
    for d in [theirs, ours] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    try run(wimlibPath, ["split", dir.path("t.wim"), theirs.appendingPathComponent("t.swm").path, "4"])
    let guid = try WimFile(path: theirs.appendingPathComponent("t.swm").path).header.guid

    let written = try WimSplitter.split(source: dir.path("t.wim"), into: ours, baseName: "t.swm",
                                        maxPartSize: 4 << 20, guid: guid)
    let theirNames = try FileManager.default.contentsOfDirectory(atPath: theirs.path).sorted()
    #expect(written.map(\.path).sorted() == theirNames)
    for name in theirNames {
        let a = try Data(contentsOf: ours.appendingPathComponent(name))
        let b = try Data(contentsOf: theirs.appendingPathComponent(name))
        #expect(a == b, "\(name) differs from wimlib's output")
    }
    try run(wimlibPath, ["verify", ours.appendingPathComponent("t.swm").path, "--ref=\(ours.path)/t*.swm"])
}

/// Table entry `i` of a synthetic WIM (metadata entries come first) is patched in place.
private func patchEntries(_ wim: inout Data, _ edit: (Int, inout [UInt8]) -> Void) {
    let bytes = [UInt8](wim)
    let table = Int(bytes.le64(56)), count = Int(bytes.le64(48) & 0x00FF_FFFF_FFFF_FFFF) / 50
    for i in 0..<count {
        var e = Array(bytes[(table + i * 50)..<(table + i * 50 + 50)])
        edit(i, &e)
        wim.replaceSubrange((table + i * 50)..<(table + i * 50 + 50), with: e)
    }
}

private func splitSynthetic(_ wim: Data, _ dir: TestDir, name: String, maxPartSize: UInt64 = 120_000) throws -> [WrittenFile] {
    let source = dir.path("\(name).wim")
    try wim.write(to: URL(fileURLWithPath: source))
    let out = dir.url.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    return try WimSplitter.split(source: source, into: out, baseName: "t.swm", maxPartSize: maxPartSize)
}

private func tableHashes(_ dir: TestDir, _ name: String, _ file: String) throws -> [[UInt8]] {
    try WimFile(path: dir.path("\(name)/\(file)")).blobTable().map(\.hash)
}

private func setHash(_ e: inout [UInt8], _ byte: UInt8) { e.replaceSubrange(30..<50, with: [UInt8](repeating: byte, count: 20)) }

@Test func splitIgnoresZeroHashDuplicateEmptyAndExtraUnreferencedEntries() throws {
    let dir = try TestDir()
    // Three images' worth of table where the header says two: entry 2 is an unreferenced extra.
    var synthetic = SyntheticWim.sample()
    synthetic.images.append(.init(name: "Extra", build: 26100, arch: 9, language: "en-US"))
    var wim = synthetic.build()
    wim.replaceSubrange(44..<48, with: [2, 0, 0, 0])
    patchEntries(&wim) { i, e in
        switch i {
        case 2: e.putLE32(0, at: 26)                               // extra metadata, refcnt 0
        case 3: for k in 30..<50 { e[k] = 0 }                      // first blob: zero hash
        case 5: setHash(&e, 0x77)
        case 6: setHash(&e, 0x77)                                  // duplicate
        case 7: e.putLE64(0, at: 16)                               // empty blob
        default: break
        }
    }
    let written = try splitSynthetic(wim, dir, name: "filtered", maxPartSize: 10_000_000)
    #expect(written.count == 1)
    let entries = try WimFile(path: dir.path("filtered/t.swm")).blobTable()
    #expect(entries.count == 13 - 4)
    #expect(entries.filter { $0.isMetadata }.count == 2)
}

@Test func splitChecksMetadataAgainstImageCount() throws {
    let dir = try TestDir()
    var unreferenced = SyntheticWim.sample().build()
    patchEntries(&unreferenced) { i, e in if i == 1 { e.putLE32(0, at: 26) } }
    #expect(throws: WimError.corrupt("the image list does not match the blob table")) {
        try splitSynthetic(unreferenced, dir, name: "unref")
    }
    var zeroHash = SyntheticWim.sample().build()
    patchEntries(&zeroHash) { i, e in if i == 1 { for k in 30..<50 { e[k] = 0 } } }
    #expect(throws: WimError.corrupt("the image list does not match the blob table")) {
        try splitSynthetic(zeroHash, dir, name: "zero")
    }
    var shared = SyntheticWim.sample().build()
    patchEntries(&shared) { i, e in if i == 0 { e.putLE32(2, at: 26) } }
    #expect(throws: WimError.corrupt("a metadata resource is shared")) {
        try splitSynthetic(shared, dir, name: "shared")
    }
}

/// Patches a real wimlib-made WIM (synthetic blobs fail wimlib's SHA-1 check): one blob loses its
/// hash and a later one repeats an earlier one's. wimlib ignores both, and so must we.
@Test(.enabled(if: hasWimlib)) func malformedTablesMatchWimlib() throws {
    let dir = try TestDir()
    let tree = dir.url.appendingPathComponent("tree")
    try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
    for i in 1...5 { try dir.writeRandom("tree/f\(i).bin", count: i * 500_000, seed: UInt64(i) + 50) }
    try run(wimlibPath, ["capture", tree.path, dir.path("m.wim"), "One", "--compress=LZX"])
    var wim = try Data(contentsOf: URL(fileURLWithPath: dir.path("m.wim")))
    let blobs = try WimFile(path: dir.path("m.wim")).blobTable().enumerated().filter { !$0.element.isMetadata }
    #expect(blobs.count >= 4)
    patchEntries(&wim) { i, e in
        if i == blobs[0].offset { for k in 30..<50 { e[k] = 0 } }
        if i == blobs[2].offset { e.replaceSubrange(30..<50, with: blobs[1].element.hash) }
    }
    try wim.write(to: URL(fileURLWithPath: dir.path("m.wim")))
    let theirs = dir.url.appendingPathComponent("theirs"), ours = dir.url.appendingPathComponent("ours")
    for d in [theirs, ours] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    try run(wimlibPath, ["split", dir.path("m.wim"), theirs.appendingPathComponent("t.swm").path, "1"])
    let guid = try WimFile(path: theirs.appendingPathComponent("t.swm").path).header.guid
    let written = try WimSplitter.split(source: dir.path("m.wim"), into: ours, baseName: "t.swm",
                                        maxPartSize: 1 << 20, guid: guid)
    let names = try FileManager.default.contentsOfDirectory(atPath: theirs.path).sorted()
    #expect(written.map(\.path).sorted() == names)
    for name in names {
        #expect(try Data(contentsOf: ours.appendingPathComponent(name)) == Data(contentsOf: theirs.appendingPathComponent(name)),
                "\(name) differs from wimlib's output")
    }
}

@Test(.enabled(if: hasWimlib)) func splitClearsBootIndexLikeWimlib() throws {
    let dir = try TestDir()
    let tree = dir.url.appendingPathComponent("tree")
    try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
    for i in 1...4 { try dir.writeRandom("tree/f\(i).bin", count: i * 700_000, seed: UInt64(i) + 20) }
    try run(wimlibPath, ["capture", tree.path, dir.path("b.wim"), "One", "--compress=LZX"])
    try dir.writeRandom("tree/g.bin", count: 300_000, seed: 99)
    try run(wimlibPath, ["append", tree.path, dir.path("b.wim"), "Two", "--boot"])
    #expect(try WimFile(path: dir.path("b.wim")).header.bootIndex == 2)
    let theirs = dir.url.appendingPathComponent("theirs"), ours = dir.url.appendingPathComponent("ours")
    for d in [theirs, ours] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    try run(wimlibPath, ["split", dir.path("b.wim"), theirs.appendingPathComponent("b.swm").path, "2"])
    let guid = try WimFile(path: theirs.appendingPathComponent("b.swm").path).header.guid
    try WimSplitter.split(source: dir.path("b.wim"), into: ours, baseName: "b.swm", maxPartSize: 2 << 20, guid: guid)
    let names = try FileManager.default.contentsOfDirectory(atPath: theirs.path).sorted()
    #expect(names.count > 1)
    for name in names {
        #expect(try Data(contentsOf: ours.appendingPathComponent(name)) == Data(contentsOf: theirs.appendingPathComponent(name)),
                "\(name) differs from wimlib's output")
    }
}

@Test func splitRejectsHostileTables() throws {
    let dir = try TestDir()
    // Entry sizes that add up to more than the file.
    var big = SyntheticWim.sample().build()
    patchEntries(&big) { i, e in if i >= 2 { e.putLE64(100_000, at: 0); e.putLE64(208, at: 8) } }
    #expect(throws: WimError.corrupt("the blob table describes more data than the file holds")) {
        try splitSynthetic(big, dir, name: "big", maxPartSize: 10_000_000)
    }
    // A resource beyond the end of the file.
    var beyond = SyntheticWim.sample().build()
    patchEntries(&beyond) { i, e in if i == 5 { e.putLE64(1 << 40, at: 8) } }
    #expect(throws: WimError.corrupt("a resource lies beyond the end of the file")) {
        try splitSynthetic(beyond, dir, name: "beyond", maxPartSize: 10_000_000)
    }
    // A solid-flagged entry.
    var solid = SyntheticWim.sample().build()
    patchEntries(&solid) { i, e in if i == 5 { e[7] |= 0x10 } }
    #expect(throws: WimError.unsupported("solid-compressed images (.esd) cannot be split")) {
        try splitSynthetic(solid, dir, name: "solid", maxPartSize: 10_000_000)
    }
    // Huge sizes are caught by the range check before any sum can overflow.
    var overflow = SyntheticWim.sample().build()
    patchEntries(&overflow) { i, e in if i >= 2 { e.putLE64(0x00FF_FFFF_FFFF_FFFF, at: 0); e[7] = 0 ; e.putLE64(0, at: 8) } }
    #expect(throws: WimError.corrupt("a resource lies beyond the end of the file")) {
        try splitSynthetic(overflow, dir, name: "overflow")
    }
    // Bad GUID length.
    let source = dir.path("g.wim")
    try SyntheticWim.sample().build().write(to: URL(fileURLWithPath: source))
    #expect(throws: WimError.unsupported("a WIM GUID is 16 bytes")) {
        try WimSplitter.split(source: source, into: dir.url, baseName: "g.swm", guid: [1, 2, 3])
    }
}

@Test func splitRefusesMoreThan65535Parts() throws {
    let dir = try TestDir()
    var synthetic = SyntheticWim(blobs: (0..<65_600).map { _ in Data([1]) },
                                 images: [.init(name: "A", build: 1, arch: 9, language: "en-US")])
    synthetic.metadataSize = 10
    var wim = synthetic.build()
    patchEntries(&wim) { i, e in
        e.replaceSubrange(30..<50, with: [UInt8(i & 0xFF), UInt8(i >> 8 & 0xFF), UInt8(i >> 16)] + [UInt8](repeating: 9, count: 17))
    }
    #expect(throws: WimError.corrupt("too many parts")) {
        try splitSynthetic(wim, dir, name: "many", maxPartSize: 1)
    }
}
