import Foundation
import Testing
import TestFixtures
@testable import RufEtchCore

private let loader = Data(repeating: 0xEF, count: 4096)

private func inspect(_ iso: SyntheticIso, in dir: TestDir) throws -> (LinuxMedia, IsoFileSystem) {
    let path = dir.path("t.iso")
    try iso.build().write(to: URL(fileURLWithPath: path))
    let fs = try IsoFileSystem(path: path)
    return (try LinuxMedia.inspect(fs), fs)
}

@Test func ubuntuLikeIsoOffersCasperPersistence() throws {
    let dir = try TestDir()
    let (media, fs) = try inspect(SyntheticIso(label: "Ubuntu 26.04.1 LTS amd64", entries: [
        ("EFI/boot/bootx64.efi", .file(loader)),
        ("EFI/boot/mmx64.efi", .file(loader)),
        ("boot/grub/grub.cfg", .file(Data("menuentry \"Try\" {\n    linux  /casper/vmlinuz  --- quiet splash\n}\n".utf8))),
        ("casper/minimal.squashfs", .file(Data(repeating: 1, count: 10_000))),
        (".disk/info", .file(Data("Ubuntu 26.04.1 LTS \"Resolute Raccoon\" - Release amd64 (20260826)\n".utf8))),
        ("ubuntu", .symlink(".")),
    ]), in: dir)
    #expect(media.persistence == .casper)
    #expect(media.efiLoaders == ["EFI/boot/bootx64.efi"])
    #expect(media.isoModeBlocker == nil)
    #expect(media.displayName == "Ubuntu 26.04.1 LTS \"Resolute Raccoon\" - Release amd64 (20260826)")
    #expect(media.skippedLinks == ["ubuntu"])
    let patched = try media.patchedConfigs(fs, usbLabel: "UBUNTU_26_0", persistence: .casper)
    #expect(Set(patched.keys) == ["boot/grub/grub.cfg"])
    #expect(String(decoding: try #require(patched["boot/grub/grub.cfg"]), as: UTF8.self)
            .contains("linux  /casper/vmlinuz persistent  --- quiet splash"))
    #expect(try media.patchedConfigs(fs, usbLabel: "UBUNTU_26_0", persistence: nil).isEmpty)
}

@Test func debianLikeIsoOffersLiveBootPersistence() throws {
    let dir = try TestDir()
    let (media, fs) = try inspect(SyntheticIso(label: "d-live 13.7.0 st amd64", entries: [
        ("EFI/boot/bootx64.efi", .file(loader)),
        ("boot/grub/grub.cfg", .file(Data("\tlinux\t/live/vmlinuz boot=live components quiet splash\n".utf8))),
        ("boot/grub/loopback.cfg", .file(Data("source /boot/grub/grub.cfg\n".utf8))),
        ("live/filesystem.squashfs", .file(Data(repeating: 1, count: 10_000))),
    ]), in: dir)
    #expect(media.persistence == .liveBoot)
    #expect(media.displayName == "d-live 13.7.0 st amd64")
    #expect(try media.patchedConfigs(fs, usbLabel: "D-LIVE_13_7", persistence: .liveBoot)
            == ["boot/grub/grub.cfg": Data("\tlinux\t/live/vmlinuz boot=live persistence components quiet splash\n".utf8)])
}

@Test func labelBasedIsoGetsItsMenusPointedAtTheUsbLabel() throws {
    let dir = try TestDir()
    let (media, fs) = try inspect(SyntheticIso(label: "Fedora-WS-Live-43", entries: [
        ("EFI/BOOT/BOOTX64.EFI", .file(loader)),
        ("EFI/BOOT/grub.cfg", .file(Data("linux /images/pxeboot/vmlinuz root=live:CDLABEL=Fedora-WS-Live-43 quiet\n".utf8))),
        ("loader/entries/fedora.conf", .file(Data("options root=live:CDLABEL=Fedora-WS-Live-43\n".utf8))),
    ]), in: dir)
    #expect(media.persistence == nil)
    let patched = try media.patchedConfigs(fs, usbLabel: "FEDORA-WS-L", persistence: nil)
    #expect(patched["EFI/BOOT/grub.cfg"] == Data("linux /images/pxeboot/vmlinuz root=live:CDLABEL=FEDORA-WS-L quiet\n".utf8))
    #expect(patched["loader/entries/fedora.conf"] == Data("options root=live:CDLABEL=FEDORA-WS-L\n".utf8))
}

@Test func isoModeNeedsUefiLoadersAndFilesFAT32CanHold() throws {
    let dir = try TestDir()
    let (noLoader, _) = try inspect(SyntheticIso(label: "BIOS ONLY", entries: [
        ("isolinux/isolinux.bin", .file(Data(repeating: 1, count: 4096))),
        ("EFI/boot/bootx64.efi", .file(Data(repeating: 1, count: 100))),   // a broken-link stub, as on Mint 21.2
    ]), in: dir)
    #expect(noLoader.isoModeBlocker?.contains("no UEFI boot files") == true)
    let efi = ["EFI/BOOT/BOOTX64.EFI"]
    #expect(LinuxMedia.blocker(loaders: efi, oversized: ["casper/huge.squashfs"], directories: [], files: [])?
        .contains("casper/huge.squashfs is larger than 4 GB") == true)
    #expect(LinuxMedia.blocker(loaders: efi, oversized: [], directories: ["proxmox"], files: []) != nil)
    #expect(LinuxMedia.blocker(loaders: efi, oversized: [], directories: ["casper_pop-os_24.04"], files: []) != nil)
    #expect(LinuxMedia.blocker(loaders: efi, oversized: [], directories: [], files: [".miso"]) != nil)
    #expect(LinuxMedia.blocker(loaders: efi, oversized: [], directories: ["casper"], files: []) == nil)
}

@Test func isoModeRefusesNamesThatDifferOnlyInCase() throws {
    let dir = try TestDir()
    let (media, fs) = try inspect(SyntheticIso(label: "CASES", entries: [
        ("EFI/boot/bootx64.efi", .file(loader)),
        ("README", .file(Data("upper".utf8))),
        ("readme", .file(Data("lower".utf8))),
    ]), in: dir)
    #expect(Set(fs.tree.files.map(\.path)).isSuperset(of: ["README", "readme"]))
    let blocker = try #require(media.isoModeBlocker)
    #expect(blocker == "README and readme differ only in case, which FAT32 cannot tell apart. Write the ISO as an image."
            || blocker == "readme and README differ only in case, which FAT32 cannot tell apart. Write the ISO as an image.")
    let efi = ["EFI/BOOT/BOOTX64.EFI"]
    #expect(LinuxMedia.blocker(loaders: efi, oversized: [], directories: ["boot"], files: ["BOOT"])
            == "boot and BOOT differ only in case, which FAT32 cannot tell apart. Write the ISO as an image.")
    #expect(LinuxMedia.blocker(loaders: efi, oversized: [], directories: ["boot", "Boot"], files: []) != nil)
    #expect(LinuxMedia.blocker(loaders: efi, oversized: [], directories: ["boot"], files: ["boot/a", "boot/b"]) == nil)
}

@Test func requiredBytesAddTenPercentAndRoomForDirectories() {
    let media = LinuxMedia(volumeLabel: "", displayName: "", efiLoaders: [], persistence: nil, totalBytes: 1_000_000_000,
                           fileCount: 1, isoModeBlocker: nil, skippedLinks: [])
    #expect(media.requiredBytes == 1_100_000_000 + (32 << 20))
}

@Test func bootConfigFilesAreReadWithinOneBudget() throws {
    let dir = try TestDir()
    let cfg = Data("linux /live/vmlinuz boot=live\n".utf8)
    let (_, fs) = try inspect(SyntheticIso(label: "MANY", entries: [
        ("EFI/boot/bootx64.efi", .file(loader)),
        ("a/grub.cfg", .file(cfg)), ("b/grub.cfg", .file(cfg)), ("c/menu.cfg", .file(cfg)),
    ]), in: dir)
    #expect(try LinuxMedia.configFiles(fs, bytes: 1 << 20, files: 3) { $0.hasSuffix(".cfg") }.count == 3)
    #expect(throws: IsoFileSystemError.tooLarge("boot configuration files")) {
        try LinuxMedia.configFiles(fs, bytes: UInt64(cfg.count * 2), files: 10) { $0.hasSuffix(".cfg") }
    }
    #expect(throws: IsoFileSystemError.tooLarge("boot configuration files")) {
        try LinuxMedia.configFiles(fs, bytes: 1 << 20, files: 2) { $0.hasSuffix(".cfg") }
    }
}
