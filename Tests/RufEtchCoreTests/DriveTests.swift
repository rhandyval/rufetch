import Foundation
import Testing
@testable import RufEtchCore

private func usbStick(_ bsd: String = "disk4", size: UInt64 = 61_524_148_224) -> [String: Any] {
    [
        "DAMediaWhole": true, "DAMediaBSDName": bsd, "DAMediaSize": NSNumber(value: size),
        "DAMediaName": "Cruzer Blade", "DADeviceVendor": "SanDisk ", "DADeviceModel": "Cruzer Blade",
        "DADeviceInternal": false, "DAMediaRemovable": true, "DAMediaEjectable": true,
        "DAMediaWritable": true, "DADeviceProtocol": "USB", "DAMediaBlockSize": NSNumber(value: 512),
        "DAAppearanceTime": NSNumber(value: 800_000_000.25),
        "DADevicePath": "IOService:/AppleARMPE/usb@1/SanDisk",
        "DAMediaPath": "IOService:/AppleARMPE/usb@1/SanDisk/IOBlockStorageDriver/Cruzer Blade",
    ]
}

// Real DiskArbitration values (macOS 26, Apple Silicon) for `hdiutil attach` of a raw image,
// the physical disk and APFS container of a mounted APFS image, and the internal SSD.
private let hdixDevice = "IOService:/IOResources/IOHDIXController/IOHDIXHDDriveOutKernel@1bb/IODiskImageBlockStorageDeviceOutKernel"

private func imageDisk(_ bsd: String, mediaName: String, mediaPath: String) -> [String: Any] {
    [
        "DAMediaWhole": true, "DAMediaBSDName": bsd, "DAMediaSize": NSNumber(value: 67_108_864),
        "DAMediaName": mediaName, "DADeviceVendor": "Apple", "DADeviceModel": "Disk Image",
        "DAMediaRemovable": true, "DAMediaEjectable": true, "DAMediaWritable": true,
        "DADeviceProtocol": "Virtual Interface", "DAMediaBlockSize": NSNumber(value: 512),
        "DADevicePath": hdixDevice, "DAMediaPath": mediaPath,
    ]
}

private let rawImage = imageDisk("disk7", mediaName: "Apple read/write Media",
                                 mediaPath: hdixDevice + "/IOBlockStorageDriver/Apple read/write Media")
private let apfsContainer = imageDisk(
    "disk8", mediaName: "AppleAPFSMedia",
    mediaPath: hdixDevice + "/IOBlockStorageDriver/Apple read/write Media/IOGUIDPartitionScheme/disk image@1/AppleAPFSContainerScheme/AppleAPFSMedia")
private let internalSSD: [String: Any] = [
    "DAMediaWhole": true, "DAMediaBSDName": "disk0", "DAMediaSize": NSNumber(value: 2_001_111_162_880),
    "DAMediaName": "APPLE SSD AP2048Z Media", "DADeviceModel": "APPLE SSD AP2048Z", "DADeviceInternal": true,
    "DAMediaRemovable": false, "DAMediaEjectable": false, "DAMediaWritable": true, "DADeviceProtocol": "Apple Fabric",
    "DADevicePath": "IOService:/AppleARMPE/arm-io@10F00000/AppleSoCIO/ans@19600000/AppleASCWrapV6/iop-ans-nub/RTBuddy(ANS2)/RTBuddyService/AppleANS3CGv2Controller/NS_01@1",
    // DiskArbitration prefers the device-tree plane for the media path when the media is in it.
    "DAMediaPath": "IODeviceTree:/arm-io@10F00000/ans@19600000/iop-ans-nub/AppleANS3CGv2Controller/@1:0",
]

@Test func parsesDiskArbitrationDescription() throws {
    let d = try #require(DriveInfo(description: usbStick()))
    #expect(d.bsdName == "disk4")
    #expect(d.vendor == "SanDisk")
    #expect(d.displayName == "SanDisk Cruzer Blade")
    #expect(d.size == 61_524_148_224)
    #expect(d.blockSize == 512)
    #expect(d.busProtocol == "USB" && d.isRemovable && !d.isInternal && !d.isVirtual)
    #expect(d.mediaPath == "IOService:/AppleARMPE/usb@1/SanDisk/IOBlockStorageDriver/Cruzer Blade")
    #expect(d.identity == DriveIdentity(bsdName: "disk4", devicePath: "IOService:/AppleARMPE/usb@1/SanDisk",
                                        mediaName: "Cruzer Blade", size: 61_524_148_224,
                                        appearanceTime: 800_000_000.25))
    #expect(d.appearanceTime == 800_000_000.25)
}

@Test func ignoresPartitions() {
    var p = usbStick("disk4s1")
    p["DAMediaWhole"] = false
    #expect(DriveInfo(description: p) == nil)
}

@Test func virtualDiskWithoutInternalKey() throws {
    var v = usbStick("disk9")
    v.removeValue(forKey: "DADeviceInternal")
    v["DADeviceProtocol"] = "Virtual Interface"
    v["DADeviceModel"] = "Disk Image"
    let d = try #require(DriveInfo(description: v))
    #expect(d.isVirtual && !d.isInternal)
}

@Test func detectsSynthesizedDisks() throws {
    #expect(try #require(DriveInfo(description: usbStick())).isSynthesized == false)
    #expect(try #require(DriveInfo(description: rawImage)).isSynthesized == false)
    #expect(try #require(DriveInfo(description: apfsContainer)).isSynthesized == true)
    // A device-tree media path is never a synthesized disk (the boot SSD's container has an IOService path).
    #expect(try #require(DriveInfo(description: internalSSD)).isSynthesized == false)
    var noDevice = apfsContainer; noDevice["DADevicePath"] = ""
    #expect(try #require(DriveInfo(description: noDevice)).isSynthesized == false)
}

private func verdict(_ desc: [String: Any], image: UInt64? = 1_000_000, system: Set<String> = ["disk0", "disk3"],
                     source: Set<String> = [], policy: SafetyPolicy = SafetyPolicy()) -> TargetVerdict {
    DriveSafety.verdict(for: DriveInfo(description: desc)!, imageSize: image,
                        systemDisks: system, sourceDisks: source, policy: policy)
}

@Test func safetyVerdicts() {
    #expect(verdict(usbStick()) == .ok)
    #expect(verdict(usbStick("disk0")) == .systemDisk)
    var internalDisk = usbStick("disk7"); internalDisk["DADeviceInternal"] = true
    #expect(verdict(internalDisk) == .internalDisk)
    var virtual = usbStick(); virtual["DADeviceProtocol"] = "Virtual Interface"
    #expect(verdict(virtual) == .virtualDisk)
    #expect(verdict(virtual, policy: SafetyPolicy(allowVirtualDrives: true)) == .ok)
    #expect(verdict(usbStick(), source: ["disk4"]) == .sourceDrive)
    var readOnly = usbStick(); readOnly["DAMediaWritable"] = false
    #expect(verdict(readOnly) == .readOnly)
    var hdd = usbStick(); hdd["DAMediaRemovable"] = false
    #expect(verdict(hdd) == .notRemovable)
    #expect(verdict(hdd, policy: SafetyPolicy(allowFixedExternalDrives: true)) == .ok)
    #expect(verdict(usbStick(size: 4_000_000), image: 8_000_000) == .tooSmall)
    #expect(verdict(usbStick(size: 256_000_000_000)) == .large)
    var unflagged = usbStick(); unflagged.removeValue(forKey: "DADeviceInternal")
    unflagged["DAMediaRemovable"] = false; unflagged["DAMediaEjectable"] = false
    #expect(verdict(unflagged) == .internalDisk)
    #expect(verdict(unflagged, policy: SafetyPolicy(allowFixedExternalDrives: true)) == .internalDisk)
    #expect(verdict(usbStick(), source: SystemDisks.backingDisks(of: "disk4s1")) == .sourceDrive)
    #expect(verdict(usbStick(size: 0), image: nil) == .tooSmall)
    #expect(TargetVerdict.large.isSelectable && !TargetVerdict.tooSmall.isSelectable)
}

@Test func internalSDCardReaderIsAllowedOnlyForRemovableSD() {
    var sd = usbStick(); sd["DADeviceInternal"] = true; sd["DADeviceProtocol"] = "Secure Digital"
    #expect(verdict(sd) == .ok)
    #expect(verdict(sd, system: ["disk4"]) == .systemDisk)
    #expect(verdict(sd, source: ["disk4"]) == .sourceDrive)
    var readOnly = sd; readOnly["DAMediaWritable"] = false
    #expect(verdict(readOnly) == .readOnly)
    #expect(verdict(sd, image: 100_000_000_000) == .tooSmall)
    var fixedSD = sd; fixedSD["DAMediaRemovable"] = false
    #expect(verdict(fixedSD) == .internalDisk)
    var internalUSB = usbStick(); internalUSB["DADeviceInternal"] = true
    #expect(verdict(internalUSB) == .internalDisk)
}

@Test func appearanceTimeDefaultsToZeroAndChangesIdentity() throws {
    var d = usbStick(); d.removeValue(forKey: "DAAppearanceTime")
    let a = try #require(DriveInfo(description: d))
    #expect(a.appearanceTime == 0)
    let b = try #require(DriveInfo(description: usbStick()))
    #expect(a.identity != b.identity)
}

@Test func synthesizedContainerIsRefused() {
    let allowVirtual = SafetyPolicy(allowVirtualDrives: true)
    #expect(verdict(rawImage, policy: allowVirtual) == .ok)
    #expect(verdict(apfsContainer, policy: allowVirtual) == .synthesized)
    #expect(verdict(apfsContainer) == .synthesized)   // checked before the disk-image rule
    #expect(verdict(apfsContainer, system: ["disk8"]) == .systemDisk)
    #expect(TargetVerdict.synthesized.label == "Container")
    #expect(!TargetVerdict.synthesized.isSelectable)
}

@Test func mountBlocklistMatchesDevicePath() throws {
    let list = MountBlocklist(targets: [try #require(DriveInfo(description: rawImage)).identity])
    // The container's volumes live on the same device as the target, under another BSD name.
    var volume = apfsContainer; volume["DAMediaBSDName"] = "disk8s1"; volume["DAMediaWhole"] = false
    #expect(list.blocks(volume))
    #expect(list.blocks(rawImage))
    var partition = rawImage; partition["DAMediaBSDName"] = "disk7s1"; partition["DADevicePath"] = nil
    #expect(list.blocks(partition))   // same whole disk, even without a device path
    #expect(!list.blocks(usbStick()))
    #expect(!list.blocks(internalSSD))
}

@Test func mountBlocklistIgnoresEmptyDevicePath() throws {
    var stick = usbStick(); stick["DADevicePath"] = ""
    let list = MountBlocklist(targets: [try #require(DriveInfo(description: stick)).identity])
    var other = internalSSD; other["DADevicePath"] = ""
    #expect(!list.blocks(other))
    #expect(list.blocks(stick))
    #expect(MountBlocklist().isEmpty && !list.isEmpty)
}

@Test func systemDisksFromRootInfo() throws {
    let plist: [String: Any] = [
        "ParentWholeDisk": "disk3",
        "APFSPhysicalStores": [["APFSPhysicalStore": "disk0s2"]],
    ]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    #expect(try SystemDisks.parse(rootInfoPlist: data) == ["disk3", "disk0"])
    #expect(SystemDisks.wholeDisk(of: "disk3s1s1") == "disk3")
    #expect(SystemDisks.wholeDisk(of: "disk12") == "disk12")
}

@Test func currentSystemDisksIncludeBootDisk() throws {
    let disks = try SystemDisks.current()
    #expect(!disks.isEmpty)
}

@Test func emptySystemDiskListThrows() throws {
    let data = try PropertyListSerialization.data(fromPropertyList: [String: Any](), format: .xml, options: 0)
    #expect(throws: SystemDisks.Failure.self) { try SystemDisks.parse(rootInfoPlist: data) }
}

@Test func lenientInfoParseFollowsApfsStores() throws {
    let plist: [String: Any] = ["ParentWholeDisk": "disk5", "APFSPhysicalStores": [["APFSPhysicalStore": "disk4s2"]]]
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    #expect(SystemDisks.parse(infoPlist: data) == ["disk5", "disk4"])
    #expect(SystemDisks.parse(infoPlist: Data("junk".utf8)).isEmpty)
    #expect(SystemDisks.backingDisks(of: "disk99s1") == ["disk99"])
}

@Test func noNameStickWithPaddedMediaNameIsNotSynthesized() throws {
    var d = usbStick()
    let device = "IOService:/AppleARMPE/usb@1/SanDisk"
    d["DAMediaName"] = " USB DISK Media"
    d["DAMediaPath"] = device + "/IOBlockStorageDriver/ USB DISK Media"
    let drive = try #require(DriveInfo(description: d))
    #expect(drive.mediaName == "USB DISK Media")
    #expect(!drive.isSynthesized)
}

@Test func apfsContainerGuidOrMissingMediaPathIsSynthesized() throws {
    var guid = usbStick()
    guid["DAMediaContent"] = "EF57347C-0000-11AA-AA11-00306543ECAC"
    #expect(try #require(DriveInfo(description: guid)).isSynthesized)
    #expect(verdict(guid) == .synthesized)
    var noPath = usbStick(); noPath.removeValue(forKey: "DAMediaPath")
    #expect(try #require(DriveInfo(description: noPath)).isSynthesized)
    noPath["DAMediaPath"] = ""
    #expect(try #require(DriveInfo(description: noPath)).isSynthesized)
    // Without a device path nothing can be concluded (and nothing is claimed).
    noPath["DADevicePath"] = ""
    #expect(!(try #require(DriveInfo(description: noPath)).isSynthesized))
}

@Test func blocklistCanAddADisk() {
    var list = MountBlocklist()
    list.add(wholeDisk: "disk9")
    #expect(list.blocks(["DAMediaBSDName": "disk9s1"]))
    #expect(!list.blocks(["DAMediaBSDName": "disk10s1"]))
}
