import Foundation
import Testing
@testable import RufEtchCore

private func prepareJob(_ plan: DrivePlan, _ targets: [DriveIdentity]) -> JobSpec {
    JobSpec(operation: .prepareDrive(plan), targets: targets, verify: false, ejectOnSuccess: false, allowVirtualTargets: true)
}

/// Any readable file stands in for the ISO: the helper only uses its descriptor for the source-drive check.
private func sourceFile(in dir: URL) throws -> String {
    let path = dir.appendingPathComponent("source.iso").path
    try Data(repeating: 0, count: 4096).write(to: URL(fileURLWithPath: path))
    return path
}

private func readDevice(_ bsdName: String, count: Int) throws -> [UInt8] {
    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/r\(bsdName)"))
    defer { try? handle.close() }
    return [UInt8](try handle.read(upToCount: count) ?? Data())
}

private func isMounted(_ bsdName: String) -> Bool {
    ((try? shell("/sbin/mount", [])) ?? "").contains("/dev/\(bsdName) on ")
}

@Suite(.serialized)
struct PrepareDriveTests {
    @Test func preparesBiosBootableMbrFat32() throws {
        let disk = try VirtualDisk(megabytes: 300)
        let identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let plan = DrivePlan(scheme: .mbr, biosBootable: true, label: "RFTEST", requiredBytes: 100 << 20)
        let events = try runHelper(prepareJob(plan, [identity]), imagePath: sourceFile(in: disk.dir)).events
        guard case .prepared(let volume)? = events.last else { Issue.record("expected .prepared, got \(events)"); return }
        #expect(volume == disk.bsdName + "s1")
        #expect(events.contains { if case .progress(let p) = $0 { return p.phase == .formatting } else { return false } })

        let mbr = try disk.readPrefix(512)
        #expect(Array(mbr[0..<440]) == BootCode.mbr)
        #expect(try shell("/usr/sbin/fdisk", ["/dev/r\(disk.bsdName)"]).contains("*1: 0C"))
        let region = try readDevice(volume, count: BootCode.fat32RegionLength)
        #expect(Array(region[0..<11]) == BootCode.fat32Jump)
        #expect(String(decoding: region[0x47..<0x52], as: UTF8.self) == "RFTEST     ")
        #expect(region.le32(0x1C) == 2048)
        #expect(Array(region[0x1800..<0x1A00]) == BootCode.fat32PE0x1800)
        #expect(!isMounted(volume))   // left for the app to mount privately
        _ = try shell("/sbin/fsck_msdos", ["-n", "/dev/r\(volume)"])   // throws unless the file system is clean
    }

    @Test func preparesGptFat32WithoutBiosCode() throws {
        let disk = try VirtualDisk(megabytes: 300)
        let identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let plan = DrivePlan(scheme: .gpt, biosBootable: false, label: "WIN11", requiredBytes: 100 << 20)
        let events = try runHelper(prepareJob(plan, [identity]), imagePath: sourceFile(in: disk.dir)).events
        guard case .prepared(let volume)? = events.last else { Issue.record("expected .prepared, got \(events)"); return }
        let list = try shell("/usr/sbin/diskutil", ["list", disk.bsdName])
        #expect(list.contains("GUID_partition_scheme"))
        #expect(list.contains("Microsoft Basic Data"))
        let mbr = try disk.readPrefix(512)
        #expect(mbr[446 + 4] == 0xEE)
        #expect(mbr[0..<440].allSatisfy { $0 == 0 })
        _ = try shell("/sbin/fsck_msdos", ["-n", "/dev/r\(volume)"])
    }

    @Test func refusesDriveThatIsTooSmall() throws {
        let disk = try VirtualDisk(megabytes: 64)
        let identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let plan = DrivePlan(scheme: .mbr, biosBootable: false, label: "X", requiredBytes: 1 << 30)
        let events = try runHelper(prepareJob(plan, [identity]), imagePath: sourceFile(in: disk.dir)).events
        guard case .failed(let message)? = events.last else { Issue.record("expected .failed, got \(events)"); return }
        #expect(message.contains("Too small"))
        #expect(try disk.readPrefix(512).allSatisfy { $0 == 0 })
    }

    @Test func refusesMoreThanOneTarget() throws {
        let a = try VirtualDisk(megabytes: 64), b = try VirtualDisk(megabytes: 64)
        let targets = try [a, b].map { try #require(DiskArbitrationReader.drive(bsdName: $0.bsdName)).identity }
        let plan = DrivePlan(scheme: .mbr, biosBootable: false, label: "X", requiredBytes: 1)
        let events = try runHelper(prepareJob(plan, targets), imagePath: sourceFile(in: a.dir)).events
        guard case .failed(let message)? = events.last else { Issue.record("expected .failed, got \(events)"); return }
        #expect(message.contains("one drive at a time"))
        #expect(try a.readPrefix(512).allSatisfy { $0 == 0 })
    }

    @Test func keepsVolumeOfMountedStickPrivate() throws {
        let stick = try MountedFatDisk(megabytes: 300)
        let identity = try #require(DiskArbitrationReader.drive(bsdName: stick.bsdName)).identity
        let plan = DrivePlan(scheme: .mbr, biosBootable: true, label: "RFTEST", requiredBytes: 100 << 20)
        let events = try runHelper(prepareJob(plan, [identity]), imagePath: sourceFile(in: stick.dir)).events
        guard case .prepared(let volume)? = events.last else { Issue.record("expected .prepared, got \(events)"); return }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            #expect(publicMounts(of: stick.bsdName).isEmpty, "helper events: \(events)")
            Thread.sleep(forTimeInterval: 0.25)
        }
        let mountPoint = try VolumeMounter.mountPrivately(volume)
        defer { try? VolumeMounter.unmount(mountPoint) }
        var info = statfs()
        #expect(statfs(mountPoint.path, &info) == 0)
        #expect(withUnsafePointer(to: &info.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        } == "/dev/\(volume)")
    }

    @Test func refusesBiosBootOnGpt() throws {
        let disk = try VirtualDisk(megabytes: 64)
        let identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let plan = DrivePlan(scheme: .gpt, biosBootable: true, label: "X", requiredBytes: 1)
        let events = try runHelper(prepareJob(plan, [identity]), imagePath: sourceFile(in: disk.dir)).events
        guard case .failed(let message)? = events.last else { Issue.record("expected .failed, got \(events)"); return }
        #expect(message.contains("BIOS"))
    }

    @Test func preparesFat32WithCasperPersistence() throws {
        let disk = try VirtualDisk(megabytes: 600)
        let identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let plan = DrivePlan(scheme: .mbr, biosBootable: false, label: "UBUNTU", requiredBytes: 300 << 20,
                             persistence: PersistencePlan(style: .casper, bytes: 256 << 20))
        let events = try runHelper(prepareJob(plan, [identity]), imagePath: sourceFile(in: disk.dir)).events
        guard case .prepared(let volume)? = events.last else { Issue.record("expected .prepared, got \(events)"); return }
        #expect(volume == disk.bsdName + "s1")
        let table = try shell("/usr/sbin/fdisk", ["/dev/r\(disk.bsdName)"])
        #expect(table.contains("*1: 0C") && table.contains(" 2: 83"))
        _ = try shell("/sbin/fsck_msdos", ["-n", "/dev/r\(volume)"])
        _ = try shell(e2fsckPath, ["-fn", "/dev/r\(disk.bsdName)s2"])
        let ext4 = try Ext4Peek(path: "/dev/\(disk.bsdName)s2")
        #expect(ext4.label == "casper-rw")
        #expect(try ext4.file("persistence.conf") == nil)
        #expect(!isMounted(volume))
    }

    @Test func liveBootPersistenceOverOldDataChecksClean() throws {
        let disk = try VirtualDisk(megabytes: 700)
        try fillWithNoise(disk.bsdName, megabytes: 700)
        let identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let plan = DrivePlan(scheme: .gpt, biosBootable: false, label: "DEBIAN", requiredBytes: 300 << 20,
                             persistence: PersistencePlan(style: .liveBoot, bytes: 300 << 20))
        let events = try runHelper(prepareJob(plan, [identity]), imagePath: sourceFile(in: disk.dir)).events
        guard case .prepared(let volume)? = events.last else { Issue.record("expected .prepared, got \(events)"); return }
        let table = try readDevice(disk.bsdName, count: 3 * 512)
        #expect(Array(table[(1024 + 128)..<(1024 + 144)]) == PartitionLayout.guidBytes(PartitionLayout.linuxDataType))
        _ = try shell("/sbin/fsck_msdos", ["-n", "/dev/r\(volume)"])
        _ = try shell(e2fsckPath, ["-fn", "/dev/r\(disk.bsdName)s2"])   // stale bytes under lazy inode tables are fine
        let ext4 = try Ext4Peek(path: "/dev/\(disk.bsdName)s2")
        #expect(ext4.label == "persistence")
        #expect(try ext4.file("persistence.conf") == Data("/ union\n".utf8))
        #expect(events.contains { if case .progress(let p) = $0 { return p.detail?.contains("persistence") == true } else { return false } })
    }

    @Test func preparesExfatOnGpt() throws {
        let disk = try VirtualDisk(megabytes: 300)
        let identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let plan = DrivePlan(scheme: .gpt, biosBootable: false, label: "RF Data", requiredBytes: 1, fileSystem: .exfat)
        let events = try runHelper(prepareJob(plan, [identity]), imagePath: sourceFile(in: disk.dir)).events
        guard case .prepared(let volume)? = events.last else { Issue.record("expected .prepared, got \(events)"); return }
        let check = try shell("/sbin/fsck_exfat", ["-n", "/dev/r\(volume)"])
        #expect(check.contains("Volume name is RF Data"))
        #expect(!isMounted(volume))
        #expect(!hdiutilInfo().contains("exfat.img"))   // the helper's temporary image is gone
    }

    @Test func refusesPersistenceOnExfat() throws {
        let disk = try VirtualDisk(megabytes: 64)
        let identity = try #require(DiskArbitrationReader.drive(bsdName: disk.bsdName)).identity
        let plan = DrivePlan(scheme: .mbr, biosBootable: false, label: "X", requiredBytes: 1, fileSystem: .exfat,
                             persistence: PersistencePlan(style: .casper, bytes: 1 << 30))
        let events = try runHelper(prepareJob(plan, [identity]), imagePath: sourceFile(in: disk.dir)).events
        guard case .failed(let message)? = events.last else { Issue.record("expected .failed, got \(events)"); return }
        #expect(message.contains("FAT32"))
        #expect(try disk.readPrefix(512).allSatisfy { $0 == 0 })
    }
}
