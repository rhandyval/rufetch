import Foundation
import Testing
@testable import RufEtchCore

private let sampleJob = JobSpec(
    operation: .flashImage(path: "/tmp/a b.img"),
    targets: [DriveIdentity(bsdName: "disk4", devicePath: "IOService:/x", mediaName: "Cruzer", size: 61_524_148_224, appearanceTime: 123.5)],
    verify: true,
    ejectOnSuccess: false,
    allowVirtualTargets: false
)

@Test func jobSpecRoundTrips() throws {
    let data = try JSONEncoder().encode(sampleJob)
    #expect(try JSONDecoder().decode(JobSpec.self, from: data) == sampleJob)
}

@Test func helperEventsRoundTripAsLines() throws {
    let events: [HelperEvent] = [
        .progress(ProgressSnapshot(phase: .writing, bytesDone: 10, bytesTotal: 100,
                                   fraction: 0.1, bytesPerSecond: 5, secondsRemaining: 18)),
        .log("line with\nnewline"),
        .targetFailed(bsdName: "disk5", message: "unplugged"),
        .done(sha256: "ab", bytesWritten: 100, failedTargets: ["disk5"], verified: true),
        .done(sha256: "cd", bytesWritten: 7, failedTargets: [], verified: false),
        .failed(message: "boom"),
    ]
    var stream = Data()
    for e in events { stream.append(try MessageCoding.encode(e)) }
    var framer = LineFramer()
    // Feed in awkward 7-byte pieces to exercise partial lines.
    var lines: [Data] = []
    var i = 0
    while i < stream.count {
        lines += framer.append(stream.subdata(in: i..<min(i + 7, stream.count)))
        i += 7
    }
    let decoded = try lines.map { try MessageCoding.decode(HelperEvent.self, from: $0) }
    #expect(decoded == events)
}

@Test func encodedMessageIsOneLine() throws {
    let data = try MessageCoding.encode(AppCommand.cancel)
    #expect(data.last == 0x0A)
    #expect(data.dropLast().contains(0x0A) == false)
}

@Test func framerDropsOversizedLine() {
    var framer = LineFramer()
    let lines = framer.append(Data(repeating: 0x41, count: 2 << 20))
    #expect(lines.isEmpty)
    #expect(framer.overflowed)
}

@Test func testModeNeverAppliesToRoot() {
    #expect(TestMode.isEnabled(euid: 501, environment: ["RUFETCH_TEST_MODE": "1"]))
    #expect(!TestMode.isEnabled(euid: 0, environment: ["RUFETCH_TEST_MODE": "1"]))
    #expect(!TestMode.isEnabled(euid: 501, environment: [:]))
    #expect(!TestMode.isEnabled(euid: 501, environment: ["RUFETCH_TEST_MODE": "true"]))
}

@Test func newEventsAndPlansRoundTrip() throws {
    let events: [HelperEvent] = [
        .prepared(volume: "disk4s1"),
        .progress(ProgressSnapshot(phase: .copying, bytesDone: 1, bytesTotal: 2, fraction: 0.5,
                                   bytesPerSecond: 3, secondsRemaining: nil, detail: "sources/boot.wim")),
        .progress(ProgressSnapshot(phase: .formatting, bytesDone: 0, bytesTotal: nil, fraction: 0,
                                   bytesPerSecond: 0, secondsRemaining: nil)),
    ]
    for event in events {
        #expect(try MessageCoding.decode(HelperEvent.self, from: MessageCoding.encode(event).dropLast()) == event)
    }
    let plan = DrivePlan(scheme: .mbr, biosBootable: true, label: "WIN11", requiredBytes: 9 << 30)
    #expect(try JSONDecoder().decode(DrivePlan.self, from: JSONEncoder().encode(plan)) == plan)
}

@Test func progressWithoutDetailStillDecodes() throws {
    let json = #"{"phase":"writing","bytesDone":1,"bytesTotal":2,"fraction":0.5,"bytesPerSecond":0}"#
    let snapshot = try JSONDecoder().decode(ProgressSnapshot.self, from: Data(json.utf8))
    #expect(snapshot.detail == nil)
    #expect(snapshot.phase == .writing)
}

@Test func prepareDriveJobRoundTrips() throws {
    var job = sampleJob
    job.operation = .prepareDrive(DrivePlan(scheme: .gpt, biosBootable: false, label: "WIN11", requiredBytes: 1))
    #expect(try JSONDecoder().decode(JobSpec.self, from: JSONEncoder().encode(job)) == job)
}

@Test func drivePlansWithExfatAndPersistenceRoundTrip() throws {
    let plans = [
        DrivePlan(scheme: .gpt, biosBootable: false, label: "DATA", requiredBytes: 1, fileSystem: .exfat),
        DrivePlan(scheme: .mbr, biosBootable: false, label: "UBUNTU", requiredBytes: 7 << 30,
                  persistence: PersistencePlan(style: .casper, bytes: 4 << 30)),
    ]
    for plan in plans {
        #expect(try JSONDecoder().decode(DrivePlan.self, from: JSONEncoder().encode(plan)) == plan)
    }
    #expect(DrivePlan(scheme: .mbr, biosBootable: true, label: "X", requiredBytes: 1).fileSystem == .fat32)
}

@Test func persistenceStylesFollowCasperAndLiveBoot() {
    let casper = PersistencePlan(style: .casper, bytes: 1 << 30)
    #expect(casper.label == "casper-rw" && casper.kernelOption == "persistent" && casper.rootFiles.isEmpty)
    let live = PersistencePlan(style: .liveBoot, bytes: 1 << 30)
    #expect(live.label == "persistence" && live.kernelOption == "persistence")
    #expect(live.rootFiles == ["persistence.conf": Data("/ union\n".utf8)])
}

@Test func drivePlanValidation() {
    func error(_ plan: DrivePlan) -> String? { plan.validationError() }
    #expect(error(DrivePlan(scheme: .mbr, biosBootable: true, label: "X", requiredBytes: 1)) == nil)
    #expect(error(DrivePlan(scheme: .gpt, biosBootable: true, label: "X", requiredBytes: 1))?.contains("MBR") == true)
    #expect(error(DrivePlan(scheme: .mbr, biosBootable: true, label: "X", requiredBytes: 1, fileSystem: .exfat))?
        .contains("FAT32") == true)
    #expect(error(DrivePlan(scheme: .mbr, biosBootable: false, label: "X", requiredBytes: 1, fileSystem: .exfat,
                            persistence: PersistencePlan(style: .casper, bytes: 1 << 30)))?.contains("FAT32") == true)
    #expect(error(DrivePlan(scheme: .mbr, biosBootable: false, label: "X", requiredBytes: 1,
                            persistence: PersistencePlan(style: .casper, bytes: 100 << 20)))?.contains("256 MB") == true)
}

@Test func exfatLabelsKeepCaseAndDropForbiddenCharacters() {
    #expect(ExFAT.label(from: "My Files") == "My Files")
    #expect(ExFAT.label(from: "Backup: 2026/11") == "Backup 2026")   // ":" and "/" dropped, then 11 characters
    #expect(ExFAT.label(from: "  ") == "USB")
    #expect(ExFAT.label(from: "Fotos 😀 Sommer").utf16.count <= 11)
}
