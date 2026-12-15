import Foundation
import Testing
@testable import RufEtchCore

private struct HelperDidNotPrepare: Error { let events: [HelperEvent] }

/// Format only has no image: the app hands the helper /dev/null for the source-drive check.
private func prepare(_ plan: DrivePlan, _ target: DriveIdentity) throws -> String {
    let spec = JobSpec(operation: .prepareDrive(plan), targets: [target], verify: false, ejectOnSuccess: false,
                       allowVirtualTargets: true)
    let events = try runHelper(spec, imagePath: "/dev/null").events
    guard case .prepared(let volume)? = events.last else { throw HelperDidNotPrepare(events: events) }
    return volume
}

@Suite(.serialized)
struct FormatJobTests {
    @Test func formatsFat32OnMbrAndChecksIt() throws {
        let disk = try VirtualDisk(megabytes: 300)
        let target = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let plan = DrivePlan(scheme: .mbr, biosBootable: false, label: "RF STICK", requiredBytes: 64 << 20)
        let job = FormatJob(isCancelled: { false }, onProgress: { _ in }, onLog: { _ in })
        let result = try job.run(FormatRequest(target: target, drivePlan: plan, verify: true, eject: false,
                                               mountWhenDone: false), prepareDrive: prepare)
        #expect(result.verified)
        #expect(result.volume == disk.bsdName + "s1")
        #expect(try shell("/usr/sbin/fdisk", ["/dev/r\(disk.bsdName)"]).contains("*1: 0C"))
        _ = try shell("/sbin/fsck_msdos", ["-n", "/dev/r\(result.volume)"])
        #expect(publicMounts(of: disk.bsdName).isEmpty)
    }

    @Test func formatsExfatOnGptAndChecksIt() throws {
        let disk = try VirtualDisk(megabytes: 300)
        let target = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let plan = DrivePlan(scheme: .gpt, biosBootable: false, label: "Backup 2026", requiredBytes: 64 << 20,
                             fileSystem: .exfat)
        let job = FormatJob(isCancelled: { false }, onProgress: { _ in }, onLog: { _ in })
        let result = try job.run(FormatRequest(target: target, drivePlan: plan, verify: true, eject: false,
                                               mountWhenDone: false), prepareDrive: prepare)
        #expect(result.verified)
        #expect(try shell("/sbin/fsck_exfat", ["-n", "/dev/r\(result.volume)"]).contains("Volume name is Backup 2026"))
        #expect(publicMounts(of: disk.bsdName).isEmpty)
    }
}
