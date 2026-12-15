import Foundation
import Testing
import TestFixtures
@testable import RufEtchCore

private struct HelperDidNotPrepare: Error { let events: [HelperEvent] }

private let grub = """
menuentry "Try or Install Ubuntu" {
    linux  /casper/vmlinuz  --- quiet splash
    initrd /casper/initrd
}
"""

@Suite(.serialized)
struct LinuxInstallJobTests {
    @Test func writesAnIsoModeDriveWithCasperPersistence() throws {
        let disk = try VirtualDisk(megabytes: 600)
        let isoPath = disk.dir.appendingPathComponent("live.iso").path
        var iso = SyntheticIso(label: "Ubuntu 26.04.1 LTS amd64", entries: [
            ("EFI/boot/bootx64.efi", .file(patternData(megabytes: 1))),
            ("boot/grub/grub.cfg", .file(Data(grub.utf8))),
            ("casper/vmlinuz", .file(patternData(megabytes: 2))),
            ("casper/minimal.squashfs", .split([patternData(megabytes: 3), patternData(megabytes: 1)])),
            ("pool/main/a.deb", .file(Data("deb".utf8))),
            ("firmware/a.deb", .symlink("../pool/main/a.deb", inContinuationArea: true)),
            ("ubuntu", .symlink(".")),
        ])
        iso.hybridMBR = true
        try iso.build().write(to: URL(fileURLWithPath: isoPath))
        #expect(try IsoImage.inspect(path: isoPath)?.isHybrid == true)

        let fs = try IsoFileSystem(path: isoPath)
        let media = try LinuxMedia.inspect(fs)
        #expect(media.persistence == .casper && media.isoModeBlocker == nil)
        let label = FAT32.label(from: media.volumeLabel, fallback: "LINUX")
        let persistence = PersistencePlan(style: .casper, bytes: 256 << 20)
        let target = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let request = InstallRequest(
            target: target,
            drivePlan: DrivePlan(scheme: .mbr, biosBootable: false, label: label,
                                 requiredBytes: media.requiredBytes + persistence.bytes, persistence: persistence),
            copyPlan: CopyPlan(source: fs, extraFiles: try media.patchedConfigs(fs, usbLabel: label, persistence: .casper)),
            verify: true, eject: false)
        let job = InstallJob(isCancelled: { false }, onProgress: { _ in }, onLog: { _ in })
        let result = try job.run(request) { plan, target in
            let spec = JobSpec(operation: .prepareDrive(plan), targets: [target], verify: false,
                               ejectOnSuccess: false, allowVirtualTargets: true)
            let events = try runHelper(spec, imagePath: isoPath).events
            guard case .prepared(let volume)? = events.last else { throw HelperDidNotPrepare(events: events) }
            return volume
        }
        #expect(result.verified)
        #expect(result.fileCount == 6)   // 5 files (a.deb twice) plus the patched grub.cfg

        let volume = try VolumeMounter.mountPrivately(disk.bsdName + "s1", readOnly: true)
        defer { try? VolumeMounter.unmount(volume) }
        #expect(try String(contentsOf: volume.appendingPathComponent("boot/grub/grub.cfg"), encoding: .utf8)
                .contains("linux  /casper/vmlinuz persistent  --- quiet splash"))
        #expect(try Data(contentsOf: volume.appendingPathComponent("casper/minimal.squashfs"))
                == patternData(megabytes: 3) + patternData(megabytes: 1))
        #expect(try String(contentsOf: volume.appendingPathComponent("firmware/a.deb"), encoding: .utf8) == "deb")
        #expect(!FileManager.default.fileExists(atPath: volume.appendingPathComponent("ubuntu").path))
        #expect(try volume.resourceValues(forKeys: [.volumeNameKey]).volumeName == "UBUNTU_26_0")
        _ = try shell(e2fsckPath, ["-fn", "/dev/r\(disk.bsdName)s2"])
        #expect(try Ext4Peek(path: "/dev/\(disk.bsdName)s2").label == "casper-rw")
    }
}
