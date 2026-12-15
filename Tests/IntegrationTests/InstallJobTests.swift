import Foundation
import Testing
import TestFixtures
@testable import RufEtchCore

private struct HelperDidNotPrepare: Error { let events: [HelperEvent] }

private struct Fixture {
    let disk: VirtualDisk
    let iso: String
    let mount: IsoMount
    let target: DriveIdentity
    let plan: DrivePlan
    let media: WindowsMedia

    init() throws {
        disk = try VirtualDisk(megabytes: 300)
        let tree = disk.dir.appendingPathComponent("iso")
        for d in ["efi/boot", "sources"] {
            try FileManager.default.createDirectory(at: tree.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        try Data("bootmgr".utf8).write(to: tree.appendingPathComponent("bootmgr"))
        try patternData(megabytes: 1).write(to: tree.appendingPathComponent("efi/boot/bootx64.efi"))
        try patternData(megabytes: 3).write(to: tree.appendingPathComponent("sources/boot.wim"))
        try SyntheticWim.sample().build().write(to: tree.appendingPathComponent("sources/install.wim"))
        iso = disk.dir.appendingPathComponent("win.iso").path
        _ = try shell("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-udf",
                                           "-udf-volume-name", "CCCOMA_X64FRE_EN-US_DV9", "-o", iso, tree.path])
        mount = try IsoMount(isoPath: iso)
        media = try #require(try WindowsMedia.inspect(root: mount.root))
        target = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        plan = DrivePlan(scheme: .mbr, biosBootable: true, label: FAT32.label(from: media.volumeName),
                         requiredBytes: media.requiredBytes)
    }

    func request(extraFiles: [String: Data], verify: Bool = true) -> InstallRequest {
        InstallRequest(
            target: target, drivePlan: plan,
            copyPlan: CopyPlan(sourceRoot: mount.root, installImage: media.installImage, splitInstallImage: true,
                               partSize: 250_000, extraFiles: extraFiles),
            verify: verify, eject: false)
    }

    func prepare(_ plan: DrivePlan, _ target: DriveIdentity) throws -> String {
        let spec = JobSpec(operation: .prepareDrive(plan), targets: [target], verify: false,
                           ejectOnSuccess: false, allowVirtualTargets: true)
        let events = try runHelper(spec, imagePath: iso).events
        guard case .prepared(let volume)? = events.last else { throw HelperDidNotPrepare(events: events) }
        return volume
    }

    /// No mount of the target's partition may be left behind, hidden or not.
    func isMounted() throws -> Bool {
        try shell("/sbin/mount", []).contains("/dev/\(disk.bsdName)s1 on ")
    }
}

@Suite(.serialized)
struct InstallJobTests {
    @Test func writesAWindowsInstallerEndToEnd() throws {
        let disk = try VirtualDisk(megabytes: 300)
        let tree = disk.dir.appendingPathComponent("iso")
        for d in ["efi/boot", "sources"] {
            try FileManager.default.createDirectory(at: tree.appendingPathComponent(d), withIntermediateDirectories: true)
        }
        try Data("bootmgr".utf8).write(to: tree.appendingPathComponent("bootmgr"))
        try patternData(megabytes: 1).write(to: tree.appendingPathComponent("efi/boot/bootx64.efi"))
        try patternData(megabytes: 3).write(to: tree.appendingPathComponent("sources/boot.wim"))
        try SyntheticWim.sample().build().write(to: tree.appendingPathComponent("sources/install.wim"))
        let iso = disk.dir.appendingPathComponent("win.iso").path
        _ = try shell("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-udf",
                                           "-udf-volume-name", "CCCOMA_X64FRE_EN-US_DV9", "-o", iso, tree.path])
        let mount = try IsoMount(isoPath: iso)
        defer { mount.detach() }
        let media = try #require(try WindowsMedia.inspect(root: mount.root))
        #expect(media.family == .windows11)

        let target = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let plan = DrivePlan(scheme: .mbr, biosBootable: true, label: FAT32.label(from: media.volumeName),
                             requiredBytes: media.requiredBytes)
        var options = WindowsCustomization()
        options.bypassRequirements = true
        let xml = try #require(UnattendBuilder.xml(options, architecture: media.architecture, uiLanguage: media.defaultLanguage))
        let request = InstallRequest(
            target: target, drivePlan: plan,
            copyPlan: CopyPlan(sourceRoot: mount.root, installImage: media.installImage, splitInstallImage: true,
                               partSize: 250_000, extraFiles: ["autounattend.xml": Data(xml.utf8)]),
            verify: true, eject: false)
        var phases = Set<FlashPhase>()
        let job = InstallJob(isCancelled: { false }, onProgress: { phases.insert($0.phase) }, onLog: { _ in })
        let result = try job.run(request) { plan, target in
            let spec = JobSpec(operation: .prepareDrive(plan), targets: [target], verify: false,
                               ejectOnSuccess: false, allowVirtualTargets: true)
            let events = try runHelper(spec, imagePath: iso).events
            guard case .prepared(let volume)? = events.last else { throw HelperDidNotPrepare(events: events) }
            return volume
        }
        #expect(result.verified)
        #expect(result.fileCount == 3 + 3 + 1)   // bootmgr, bootx64.efi, boot.wim; 3 .swm parts; the answer file
        #expect(phases.isSuperset(of: [.copying, .verifying]))

        let volume = try VolumeMounter.mountPrivately(disk.bsdName + "s1")
        defer { try? VolumeMounter.unmount(volume) }
        for path in ["bootmgr", "efi/boot/bootx64.efi", "sources/boot.wim"] {
            #expect(try Data(contentsOf: volume.appendingPathComponent(path)) == Data(contentsOf: mount.root.appendingPathComponent(path)))
        }
        #expect(try WimFile(path: volume.appendingPathComponent("sources/install.swm").path).header.totalParts == 3)
        #expect(!FileManager.default.fileExists(atPath: volume.appendingPathComponent("sources/install.wim").path))
        #expect(try String(contentsOf: volume.appendingPathComponent("autounattend.xml"), encoding: .utf8) == xml)
        #expect(try volume.resourceValues(forKeys: [.volumeNameKey]).volumeName == "CCCOMA_X64F")
    }

    @Test func refusesWhenTheDriveChangedAfterPreparing() throws {
        let disk = try VirtualDisk(megabytes: 64)
        var target = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        target.appearanceTime += 1
        let request = InstallRequest(
            target: target, drivePlan: DrivePlan(scheme: .gpt, biosBootable: false, label: "X", requiredBytes: 1),
            copyPlan: CopyPlan(sourceRoot: disk.dir, installImage: "sources/install.wim", splitInstallImage: false),
            verify: false, eject: false)
        let job = InstallJob(isCancelled: { false }, onProgress: { _ in }, onLog: { _ in })
        #expect(throws: InstallError.driveChanged) {
            try job.run(request) { _, _ in disk.bsdName + "s1" }
        }
    }

    @Test func cancellingDuringVerifyKeepsTheFilesAndUnmounts() throws {
        let f = try Fixture()
        defer { f.mount.detach() }
        var finishing = false
        let job = InstallJob(isCancelled: { finishing }, onProgress: { if $0.phase == .finishing { finishing = true } },
                             onLog: { _ in })
        let result = try job.run(f.request(extraFiles: ["autounattend.xml": Data("<unattend/>".utf8)]), prepareDrive: f.prepare)
        #expect(!result.verified)
        #expect(!result.ejected)
        #expect(result.fileCount == 7)
        #expect(try !f.isMounted())
    }

    @Test func aWriteFailureLeavesNoPrivateMount() throws {
        let f = try Fixture()
        defer { f.mount.detach() }
        let tooLong = String(repeating: "a", count: 300)
        let job = InstallJob(isCancelled: { false }, onProgress: { _ in }, onLog: { _ in })
        #expect(throws: (any Error).self) {
            try job.run(f.request(extraFiles: [tooLong: Data("x".utf8)]), prepareDrive: f.prepare)
        }
        #expect(try !f.isMounted())
    }
}
