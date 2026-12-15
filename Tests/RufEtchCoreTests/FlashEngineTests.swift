import CryptoKit
import Foundation
import Testing
@testable import RufEtchCore

private func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

private func emptyDevice(_ dir: TestDir, _ name: String) throws -> FileBlockDevice {
    FileManager.default.createFile(atPath: dir.path(name), contents: nil)
    return try FileBlockDevice(path: dir.path(name), name: name)
}

/// Fails every write after the first `failAfter` writes, like an unplugged stick.
private final class FailingDevice: BlockDevice {
    let name = "bad"
    let failAfter: Int
    private var writes = 0
    init(failAfter: Int) { self.failAfter = failAfter }
    func write(_ buffer: UnsafeRawBufferPointer, at offset: UInt64) throws {
        writes += 1
        if writes > failAfter { throw DeviceError.io(name, ENXIO) }
    }
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws { throw DeviceError.io(name, ENXIO) }
    func synchronize() throws {}
}

/// Writes correctly but reads back one flipped byte per chunk.
private final class CorruptingDevice: BlockDevice {
    let inner: FileBlockDevice
    var name: String { inner.name }
    init(_ inner: FileBlockDevice) { self.inner = inner }
    func write(_ buffer: UnsafeRawBufferPointer, at offset: UInt64) throws { try inner.write(buffer, at: offset) }
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws {
        try inner.read(into: buffer, at: offset)
        buffer[0] ^= 0xFF
    }
    func synchronize() throws {}
}

private let chunk = 64 * 1024

@Test func writesAndVerifiesSingleTarget() throws {
    let dir = try TestDir()
    let data = try dir.writeRandom("a.img", count: 1_000_123)   // not a multiple of 512
    let dev = try emptyDevice(dir, "dev1")
    var phases = Set<FlashPhase>()
    var last: ProgressSnapshot?
    let engine = FlashEngine(chunkSize: chunk, onProgress: { phases.insert($0.phase); last = $0 })
    let result = try engine.run(image: try FileImageReader(path: dir.path("a.img")), devices: [dev], verify: true)
    #expect(result.sha256 == sha(data))
    #expect(result.bytesWritten == 1_000_123)
    #expect(result.failed.isEmpty)
    let written = try Data(contentsOf: URL(fileURLWithPath: dir.path("dev1")))
    #expect(written.count == 1_000_448)                          // padded to 512
    #expect(written.prefix(1_000_123) == data)
    #expect(written.suffix(325).allSatisfy { $0 == 0 })
    #expect(phases == [.writing, .verifying])
    #expect(last?.phase == .verifying && last?.fraction == 1)
}

@Test func failedTargetDoesNotStopOthers() throws {
    let dir = try TestDir()
    let data = try dir.writeRandom("a.img", count: 500_000)
    let good = try emptyDevice(dir, "good")
    var reported: [String] = []
    let engine = FlashEngine(chunkSize: chunk, onTargetFailed: { name, _ in reported.append(name) })
    let result = try engine.run(image: try FileImageReader(path: dir.path("a.img")),
                                devices: [FailingDevice(failAfter: 2), good], verify: true)
    #expect(Array(result.failed.keys) == ["bad"])
    #expect(reported == ["bad"])
    #expect(try Data(contentsOf: URL(fileURLWithPath: dir.path("good"))).prefix(500_000) == data)
}

@Test func allTargetsFailingThrows() throws {
    let dir = try TestDir()
    try dir.writeRandom("a.img", count: 500_000)
    let engine = FlashEngine(chunkSize: chunk)
    #expect(throws: FlashError.self) {
        try engine.run(image: try FileImageReader(path: dir.path("a.img")),
                       devices: [FailingDevice(failAfter: 0)], verify: false)
    }
}

@Test func verificationCatchesCorruption() throws {
    let dir = try TestDir()
    try dir.writeRandom("a.img", count: 300_000)
    let good = try emptyDevice(dir, "good")
    let liar = CorruptingDevice(try emptyDevice(dir, "liar"))
    let result = try FlashEngine(chunkSize: chunk).run(
        image: try FileImageReader(path: dir.path("a.img")), devices: [good, liar], verify: true)
    #expect(result.failed["liar"]?.contains("Verification failed") == true)
    #expect(result.failed["good"] == nil)
}

@Test func cancelStopsTheJob() throws {
    let dir = try TestDir()
    try dir.writeRandom("a.img", count: 1_000_000)
    var cancelled = false
    let engine = FlashEngine(chunkSize: chunk, isCancelled: { cancelled }, onProgress: { _ in cancelled = true })
    #expect(throws: FlashError.cancelled) {
        try engine.run(image: try FileImageReader(path: dir.path("a.img")),
                       devices: [try emptyDevice(dir, "d")], verify: false)
    }
}

@Test func emptyImageThrows() throws {
    let dir = try TestDir()
    FileManager.default.createFile(atPath: dir.path("empty.img"), contents: Data())
    #expect(throws: FlashError.emptyImage) {
        try FlashEngine(chunkSize: chunk).run(image: try FileImageReader(path: dir.path("empty.img")),
                                              devices: [try emptyDevice(dir, "d")], verify: false)
    }
}

/// Declares a size it never delivers.
private final class ShortImage: ImageReader {
    var uncompressedSize: UInt64? { 1_000_000 }
    var sourceSize: UInt64 { 0 }
    var sourceConsumed: UInt64 { 0 }
    private var left = 500_000
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let n = min(left, buffer.count)
        memset(buffer.baseAddress!, 0xAB, n)
        left -= n
        return n
    }
}

@Test func duplicateNamesThrow() throws {
    let dir = try TestDir()
    try dir.writeRandom("a.img", count: 100_000)
    FileManager.default.createFile(atPath: dir.path("x"), contents: nil)
    FileManager.default.createFile(atPath: dir.path("y"), contents: nil)
    let a = try FileBlockDevice(path: dir.path("x"), name: "same")
    let b = try FileBlockDevice(path: dir.path("y"), name: "same")
    #expect(throws: FlashError.duplicateDeviceNames) {
        try FlashEngine(chunkSize: chunk).run(image: try FileImageReader(path: dir.path("a.img")),
                                              devices: [a, b], verify: false)
    }
}

@Test func imageEndingEarlyThrows() throws {
    let dir = try TestDir()
    #expect(throws: ImageError.self) {
        try FlashEngine(chunkSize: chunk).run(image: ShortImage(),
                                              devices: [try emptyDevice(dir, "d")], verify: false)
    }
}

@Test func threeTargetsAllSucceed() throws {
    let dir = try TestDir()
    let data = try dir.writeRandom("a.img", count: 400_000)
    let devs = try ["d1", "d2", "d3"].map { try emptyDevice(dir, $0) }
    let result = try FlashEngine(chunkSize: chunk).run(
        image: try FileImageReader(path: dir.path("a.img")), devices: devs, verify: true)
    #expect(result.succeeded == ["d1", "d2", "d3"])
    #expect(result.verified)
    for n in ["d1", "d2", "d3"] {
        #expect(try Data(contentsOf: URL(fileURLWithPath: dir.path(n))).prefix(400_000) == data)
    }
}

@Test func unverifiedRunIsMarked() throws {
    let dir = try TestDir()
    try dir.writeRandom("a.img", count: 100_000)
    let result = try FlashEngine(chunkSize: chunk).run(
        image: try FileImageReader(path: dir.path("a.img")), devices: [try emptyDevice(dir, "d")], verify: false)
    #expect(!result.verified)
    #expect(result.succeeded == ["d"])
}

@Test func validSectorSizes() {
    for size in [512, 1024, 2048, 4096, 4 << 20] { #expect(FlashEngine.isValidSectorSize(size), "\(size)") }
    for size in [0, -512, 3000, 1536, 8 << 20] { #expect(!FlashEngine.isValidSectorSize(size), "\(size)") }
    #expect(FlashEngine.isValidSectorSize(8 << 20, chunkSize: 16 << 20))
}
