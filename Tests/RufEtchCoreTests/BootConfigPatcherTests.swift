import Foundation
import Testing
@testable import RufEtchCore

/// boot/grub/grub.cfg of ubuntu-26.04.1-desktop-amd64.iso (menu entries).
private let ubuntu2604 = """
menuentry "Try or Install Ubuntu" {
    set gfxpayload=keep
    linux  /casper/vmlinuz  --- quiet splash
    initrd /casper/initrd
}
menuentry "Ubuntu (safe graphics)" {
    set gfxpayload=keep
    linux  /casper/vmlinuz nomodeset  --- quiet splash
    initrd /casper/initrd
}
"""

/// boot/grub/grub.cfg of linuxmint-22.3-cinnamon-64bit.iso (first entry).
private let mint223 = """
menuentry "Start Linux Mint 22.3 Cinnamon 64-bit" --class linuxmint {
\tset gfxpayload=keep
\tlinux\t/casper/vmlinuz  boot=casper uuid=6e72f523-dc09-4880-8910-93ffa64401c5 username=mint hostname=mint iso-scan/filename=${iso_path} quiet splash --
\tinitrd\t/casper/initrd.lz
}
"""

/// Ubuntu 20.04's style: preseed and maybe-ubiquity.
private let ubuntu2004 = "\tlinux\t/casper/vmlinuz file=/cdrom/preseed/ubuntu.seed maybe-ubiquity quiet splash ---\n"

/// boot/grub/grub.cfg of debian-live-13.7.0-amd64-standard.iso (live entry and a commented example).
private let debian137 = """
menuentry "Live system (amd64)" --hotkey=l {
\tlinux\t/live/vmlinuz-6.12.107+deb13-amd64 boot=live components quiet splash findiso=${iso_path}
\tinitrd\t/live/initrd.img-6.12.107+deb13-amd64
}
# linux /live/vmlinuz-6.12.107+deb13-amd64 boot=live components quiet splash findiso=${iso_path} custom options here
"""

@Test func addsPersistentToUbuntu2604() throws {
    let out = try #require(BootConfigPatcher.addPersistence(ubuntu2604, style: .casper))
    #expect(out.contains("    linux  /casper/vmlinuz persistent  --- quiet splash\n"))
    #expect(out.contains("    linux  /casper/vmlinuz persistent nomodeset  --- quiet splash\n"))
    #expect(out.contains("    initrd /casper/initrd\n"))
}

@Test func addsPersistentAfterBootCasperForMint() throws {
    let out = try #require(BootConfigPatcher.addPersistence(mint223, style: .casper))
    #expect(out.contains("\tlinux\t/casper/vmlinuz  boot=casper persistent uuid=6e72f523"))
    #expect(!out.contains("/casper/vmlinuz persistent"))   // only the first matching rule applies
}

@Test func olderUbuntuGetsPersistentBeforePreseedAndLosesMaybeUbiquity() throws {
    #expect(BootConfigPatcher.addPersistence(ubuntu2004, style: .casper)
            == "\tlinux\t/casper/vmlinuz persistent file=/cdrom/preseed/ubuntu.seed  quiet splash ---\n")
}

@Test func addsPersistenceAfterBootLiveForDebian() throws {
    let out = try #require(BootConfigPatcher.addPersistence(debian137, style: .liveBoot))
    #expect(out.contains("\tlinux\t/live/vmlinuz-6.12.107+deb13-amd64 boot=live persistence components quiet splash"))
    #expect(out.contains("# linux /live/vmlinuz-6.12.107+deb13-amd64 boot=live components"))   // comments untouched
    #expect(BootConfigPatcher.addPersistence(debian137, style: .casper) == nil)
}

@Test func tokenMustBeAWholeFirstWordAndLineEndingsStay() {
    let text = "  LINUX\t/casper/vmlinuz.efi x\r\nlinux /casper/vmlinuz\r\nlinuxefi /casper/vmlinuz\r\n"
    #expect(BootConfigPatcher.replace(text, token: "linux", "/casper/vmlinuz", with: "/casper/vmlinuz persistent",
                                      wholeWord: true)
            == "  LINUX\t/casper/vmlinuz.efi x\r\nlinux /casper/vmlinuz persistent\r\nlinuxefi /casper/vmlinuz\r\n")
}

@Test func replacesTheIsoLabelInKernelOptionsAndSearches() throws {
    let fedora = """
    linux /images/pxeboot/vmlinuz root=live:CDLABEL=Fedora-WS-Live-43 rd.live.image quiet
    search --no-floppy --set=root -l 'Fedora-WS-Live-43'
    set default=Fedora-WS-Live-43
    """
    let out = try #require(BootConfigPatcher.replaceLabel(fedora, isoLabel: "Fedora-WS-Live-43", usbLabel: "FEDORA-WS-L"))
    #expect(out.contains("root=live:CDLABEL=FEDORA-WS-L rd.live.image"))
    #expect(out.contains("-l 'FEDORA-WS-L'"))
    #expect(out.contains("set default=Fedora-WS-Live-43"))   // not a kernel or search line
    #expect(BootConfigPatcher.replaceLabel("search --label My\\x20Live --set root", isoLabel: "My Live", usbLabel: "MY_LIVE")
            == "search --label MY_LIVE --set root")
    #expect(BootConfigPatcher.replaceLabel(fedora, isoLabel: "ARCH_202611", usbLabel: "ARCH_202611") == nil)
}
