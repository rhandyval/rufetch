import Foundation
import Testing
@testable import RufEtchCore

@Suite(.serialized)
struct VolumeMounterTests {
    @Test func mountsPrivatelyUnmountsAndEjects() throws {
        let disk = try VirtualDisk(megabytes: 100)
        _ = try shell("/sbin/newfs_msdos", ["-F", "32", "-v", "RFVOL", "/dev/r\(disk.bsdName)"])

        let mountPoint = try VolumeMounter.mountPrivately(disk.bsdName)
        let mounts = try shell("/sbin/mount", [])
        let line = try #require(mounts.split(separator: "\n").first { $0.hasPrefix("/dev/\(disk.bsdName) on ") })
        #expect(line.contains("nobrowse"))
        #expect(line.contains(mountPoint.resolvingSymlinksInPath().path))
        try Data("x".utf8).write(to: mountPoint.appendingPathComponent("file.txt"))

        try VolumeMounter.unmount(mountPoint)
        #expect(!FileManager.default.fileExists(atPath: mountPoint.path))
        let again = try VolumeMounter.mountPrivately(disk.bsdName)
        #expect(try String(contentsOf: again.appendingPathComponent("file.txt"), encoding: .utf8) == "x")
        try VolumeMounter.unmount(again)

        try VolumeMounter.eject(disk.bsdName)
        #expect(!disk.isImageAttached)
    }

    @Test func mountsPrivatelyEvenWhenAlreadyMountedPublicly() throws {
        let stick = try MountedFatDisk(megabytes: 100)
        let volume = stick.bsdName + "s1"
        #expect(!publicMounts(of: stick.bsdName).isEmpty)
        let mountPoint = try VolumeMounter.mountPrivately(volume)
        defer { try? VolumeMounter.unmount(mountPoint) }
        var info = statfs()
        #expect(statfs(mountPoint.path, &info) == 0)
        #expect(withUnsafePointer(to: &info.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        } == "/dev/\(volume)")
        #expect(publicMounts(of: stick.bsdName).count == 1)   // only the private mount remains
    }
}
