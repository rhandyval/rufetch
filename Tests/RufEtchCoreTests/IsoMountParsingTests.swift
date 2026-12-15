import Foundation
import Testing
@testable import RufEtchCore

private func plist(_ object: [String: Any]) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
}

private let me = getuid()
private let volumes: [String: IsoMount.VolumeInfo] = [
    "/mnt/msdos": .init(fsType: "msdos", readOnly: true, ownerUID: me),
    "/mnt/udf": .init(fsType: "udf", readOnly: true, ownerUID: me),
    "/mnt/cd": .init(fsType: "cd9660", readOnly: true, ownerUID: me),
    "/mnt/rw": .init(fsType: "udf", readOnly: false, ownerUID: me),
    "/mnt/other": .init(fsType: "udf", readOnly: true, ownerUID: me + 1),
]
private func fsType(_ mountPoint: String) -> IsoMount.VolumeInfo? { volumes[mountPoint] }

private func image(_ path: String, mount: String, writeable: Bool = false, owner: UInt32 = me) -> [String: Any] {
    ["image-path": path, "writeable": writeable, "owner-uid": Int(owner),
     "system-entities": [["dev-entry": "/dev/disk8s1", "mount-point": mount]]]
}

@Test func parsesAttachPlist() throws {
    let data = try plist(["system-entities": [
        ["content-hint": "Apple_partition_scheme", "dev-entry": "/dev/disk9"],
        ["dev-entry": "/dev/disk9s1", "mount-point": "/mnt/udf"],
    ]])
    let parsed = try #require(IsoMount.parse(attachPlist: data, fsType: fsType))
    #expect(parsed.device == "/dev/disk9")
    #expect(parsed.mountPoint.path == "/mnt/udf")
    #expect(IsoMount.parse(attachPlist: Data("junk".utf8), fsType: fsType) == nil)
}

@Test func attachPlistPrefersIsoFileSystemOverMsdos() throws {
    let data = try plist(["system-entities": [
        ["dev-entry": "/dev/disk7s1", "mount-point": "/mnt/msdos"],
        ["dev-entry": "/dev/disk7s2", "mount-point": "/mnt/cd"],
    ]])
    #expect(IsoMount.parse(attachPlist: data, fsType: fsType)?.mountPoint.path == "/mnt/cd")
}

@Test func attachPlistWithoutIsoFileSystemIsNil() throws {
    let data = try plist(["system-entities": [["dev-entry": "/dev/disk7s1", "mount-point": "/mnt/msdos"]]])
    #expect(IsoMount.parse(attachPlist: data, fsType: fsType) == nil)
}

@Test func infoPlistFindsMatchingImageOnly() throws {
    let data = try plist(["images": [
        image("/other/a.iso", mount: "/mnt/cd"),
        ["image-path": "/imgs/win.iso", "writeable": false, "owner-uid": Int(me), "system-entities": [
            ["dev-entry": "/dev/disk8"],
            ["dev-entry": "/dev/disk8s1", "mount-point": "/mnt/udf"],
        ]],
    ]])
    guard case .mounted(let device, let mountPoint) = IsoMount.parse(infoPlist: data, imagePath: "/imgs/win.iso", fsType: fsType)
    else { Issue.record("expected a mounted image"); return }
    #expect(device == "/dev/disk8")
    #expect(mountPoint.path == "/mnt/udf")
    #expect(IsoMount.parse(infoPlist: data, imagePath: "/imgs/none.iso", fsType: fsType) == .notAttached)
}

@Test func infoPlistFlagsAttachedImageWithoutIsoFileSystem() throws {
    let data = try plist(["images": [image("/imgs/win.iso", mount: "/mnt/msdos")]])
    #expect(IsoMount.parse(infoPlist: data, imagePath: "/imgs/win.iso", fsType: fsType) == .unreadable)
}

@Test func infoPlistRejectsUntrustedAttachments() throws {
    func result(_ entry: [String: Any]) throws -> IsoMount.Existing {
        IsoMount.parse(infoPlist: try plist(["images": [entry]]), imagePath: "/imgs/win.iso", fsType: fsType)
    }
    #expect(try result(image("/imgs/win.iso", mount: "/mnt/udf", writeable: true)) == .untrusted)
    #expect(try result(image("/imgs/win.iso", mount: "/mnt/udf", owner: me + 1)) == .untrusted)
    #expect(try result(image("/imgs/win.iso", mount: "/mnt/rw")) == .untrusted)
    #expect(try result(image("/imgs/win.iso", mount: "/mnt/other")) == .untrusted)
    var missing = image("/imgs/win.iso", mount: "/mnt/udf")
    missing["writeable"] = nil
    #expect(try result(missing) == .untrusted)
    #expect(try result(image("/imgs/win.iso", mount: "/mnt/udf")) == .mounted(device: "/dev/disk8", mountPoint: URL(fileURLWithPath: "/mnt/udf", isDirectory: true)))
}

@Test func diskImagesPicksTheWholeDiskOfTheImageAtAPath() throws {
    let data = try plist(["images": [
        ["image-path": "/imgs/other.iso", "system-entities": [["dev-entry": "/dev/disk7"]]],
        ["image-path": "/imgs/win.iso", "system-entities": [
            ["dev-entry": "/dev/disk8s1", "mount-point": "/mnt/udf"],
            ["dev-entry": "/dev/disk8"],
        ]],
    ]])
    #expect(try DiskImages.device(ofImage: "/imgs/win.iso", infoPlist: data) == "/dev/disk8")
    #expect(try DiskImages.device(ofImage: "/imgs/none.iso", infoPlist: data) == nil)
    #expect(try DiskImages.device(ofImage: "/imgs/win.iso", infoPlist: plist(["images": [Any]()])) == nil)
    #expect(throws: DiskImagesError.self) { try DiskImages.device(ofImage: "/imgs/win.iso", infoPlist: Data("junk".utf8)) }
}
