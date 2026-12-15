<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/banner-dark.svg">
  <img src="docs/banner-light.svg" width="100%" alt="RufEtch: bootable USB drives, made on a Mac">
</picture>

<p align="center">
  <a href="https://github.com/rhandyval/rufetch/releases/latest"><img src="https://img.shields.io/github/v/release/rhandyval/rufetch?color=1F63D6&label=download" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-1F63D6" alt="macOS 13 or later">
  <img src="https://img.shields.io/badge/Apple%20Silicon%20%26%20Intel-universal-1F63D6" alt="Universal: Apple Silicon and Intel">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0--or--later-1F63D6" alt="License: GPL-3.0-or-later"></a>
</p>

### Make a Windows installer USB on your Mac. Yes, really.

Tried balenaEtcher with a Windows ISO and got
[*"It looks like this is not a bootable image"*](https://forums.balena.io/t/etcher-says-it-looks-like-this-is-not-a-bootable-image-the-image-does-not-appear-to-contain-a-partition-table/4432)?
Know Rufus, but you're on a MacBook?

**RufEtch** is the Rufus you were missing on macOS, with Etcher's three-click flow.
Native. Free. Open source.

<p align="center"><img src="docs/screenshot.png" width="760" alt="RufEtch: choose an image, choose a drive, flash"></p>

<p align="center">
  <a href="https://github.com/rhandyval/rufetch/releases/latest"><b>Download RufEtch for macOS</b></a>
</p>

*We love both tools. Rufus taught us how, Etcher showed us the flow. They just don't do this on a
Mac.* RufEtch is an independent project, not affiliated with or endorsed by the Rufus or
balenaEtcher projects, balena, or Microsoft.

> **Status: early.** Working and tested on real USB drives: writing disk images, Windows 10/11
> installer USBs on FAT32, Linux ISOs in ISO mode (UEFI) with persistence, and formatting a drive.
> NTFS, BIOS boot for Linux ISO mode and the extra tools are still being built (see
> [Roadmap](#roadmap)).

## What it does

- **Disk images:** `.img`, `.iso`, `.bin`, `.raw`, and compressed `.zip`, `.gz`, `.bz2`, `.xz`.
  Decompression happens on the fly. You can write to several drives at once, and every drive is
  read back and checked against a SHA-256 of what was written.
- **Windows 10/11 installers:** RufEtch recognises a Windows ISO by itself. It then:
  - partitions the drive as GPT (UEFI) or MBR (BIOS or UEFI);
  - formats it as FAT32;
  - splits `install.wim` into parts under 4 GB;
  - copies the files and verifies every one from the drive.
- **Windows 11 options**, written to `autounattend.xml` as Rufus does:
  - skip the TPM 2.0, Secure Boot and 4 GB RAM checks;
  - skip the Microsoft-account requirement, or create a local account;
  - copy this Mac's time zone, region and keyboard;
  - skip the privacy questions;
  - turn off automatic BitLocker.
- **Linux ISOs:** written as is (DD mode), or in ISO mode. In ISO mode, RufEtch copies the ISO's
  files to a FAT32 drive that starts on UEFI PCs and stays usable as a normal drive. Hybrid ISOs
  keep DD mode as the default; ISO mode is in Advanced.
  - **Persistence** for Ubuntu and Mint (casper) and for Debian and Kali (live-boot): an ext4
    partition of the size you choose, turned on in the boot menu, as Rufus does.
  - BIOS boot in ISO mode is not supported yet.
- **Format a drive:** erase it into one empty FAT32 or exFAT volume, with MBR or GPT.
- **Safety:**
  - Internal and system disks never appear, and the helper refuses them even if asked.
  - Drives over 128 GB need a second confirmation.
  - The drive is re-checked right before every write, so a drive swapped in its place is refused.

## Requirements

macOS 13 Ventura or later, on Apple Silicon or Intel.

## Installing

1. Download `RufEtch.dmg` from the Releases page and compare its SHA-256 with the one listed
   there: `shasum -a 256 RufEtch.dmg`.
2. Drag RufEtch to Applications.
3. The first time, open RufEtch once and dismiss the warning, then go to **System Settings →
   Privacy & Security** and click **Open Anyway**. On macOS 13 and 14 you can instead right-click
   RufEtch and choose **Open**. RufEtch is not signed with an Apple Developer ID yet (see
   [SECURITY.md](SECURITY.md)), so macOS asks you to confirm.

## Permissions, and why

RufEtch asks for as little as macOS allows for writing to a raw USB drive.

| Permission | Why | What RufEtch does not do |
|---|---|---|
| **Full Disk Access** | macOS only lets apps with it open a USB drive's raw device, even through an administrator helper. RufEtch explains this when it starts and opens the right Settings page; macOS does not allow apps to switch it on themselves. | It does not read your files or other drives. |
| **Administrator password**, once per write | Only root can write to a raw disk. A small helper (`rufetch-helper`) runs for that one job and exits. | The helper does not stay installed or running in the background. |

Full Disk Access also covers copying Windows installer files onto the drive. RufEtch has no
telemetry and makes no network connections.

## How it works

- **The app runs as you.** It lists drives, inspects images, and mounts Windows ISOs read-only.
- **The helper runs as root, once per write.** The app starts it through the standard macOS
  administrator prompt. It checks that it is talking to the RufEtch app next to it. It receives
  the image as an already-open file, so root never opens a path you supplied.
- **The helper only writes the drive.**
  - For a disk image, it writes the image and reads it back.
  - For an installer or a format, it writes the partition table and empty file systems:
    - FAT32 from RufEtch's own formatter, plus BIOS boot code for Windows;
    - exFAT from macOS' `newfs_exfat`;
    - ext4 (Linux persistence) from the bundled `mke2fs`.

    exFAT and ext4 are made first in a private temporary file, so the drive is written in one
    pass and macOS never sees a half-made partition.
- **Files are copied as you.** The app mounts the new volume privately and copies the files with
  your own permissions. It then remounts the volume read-only to verify them.
- **Linux ISOs are never mounted.** The app reads them with its own ISO 9660 reader. macOS cannot
  mount hybrid ISOs, and its cd9660 driver can hang on some Linux ISOs.

Details and known limitations: [SECURITY.md](SECURITY.md).

## Building from source

Xcode is not required; the Command Line Tools are enough.

```sh
swift build && swift test          # unit and integration tests (integration tests use disk images)
scripts/build-app.sh               # universal RufEtch.app and RufEtch.dmg in dist/
```

The integration tests attach temporary disk images with `hdiutil`. They never touch real drives.
`brew install wimlib` is optional: some tests use it to cross-check RufEtch's WIM splitting.

`ThirdParty/e2fsprogs` holds the parts of e2fsprogs 1.47.4 that SwiftPM builds: `mke2fs` for the
app, and `e2fsck` for the tests. `scripts/vendor-e2fsprogs.sh` recreates it from the pinned,
checksummed release.

## Roadmap

1. ✅ Disk images (Etcher-style), verified multi-drive writing.
2. ✅ Windows installers on FAT32 · ⏳ NTFS + UEFI:NTFS for images with files over 4 GB.
3. ✅ Linux ISO mode (UEFI) with persistence, FAT32/exFAT formatting · ⏳ Syslinux (BIOS), FreeDOS, ext2/3/4, UDF, full format.
4. ⏳ Tools: clone a drive, flash from a URL, download Windows ISOs, checksums, save a drive to an
   image, bad-block check.
5. ✅ App icon · ⏳ settings, log window.

## Credits

- [Rufus](https://github.com/pbatard/rufus) by Pete Batard. RufEtch follows its Windows answer
  file options and its Linux persistence and boot-menu rules, and uses ms-sys boot records as
  shipped in Rufus.
- [ms-sys](https://ms-sys.sourceforge.io/) (GPLv2 or later): the Windows 7 MBR and the FAT32
  boot record that loads BOOTMGR. They are generated by `scripts/gen-boot-code.py` from a pinned
  Rufus commit, verified by SHA-256.
- [balenaEtcher](https://github.com/balena-io/etcher): the inspiration for the three-step flow
  and read-back verification.
- [e2fsprogs](https://e2fsprogs.sourceforge.net/) by Theodore Ts'o: RufEtch ships its `mke2fs`
  (GPLv2) as a separate program, built from the source in `ThirdParty/e2fsprogs`. Its notices are in
  `RufEtch.app/Contents/Resources/Licenses`.
- [wimlib](https://wimlib.net/): RufEtch's WIM splitter matches wimlib's split layout and is
  tested against it.

## License

Copyright © 2026 rhandyval.

RufEtch is free software under the GNU General Public License, version 3 or later (see
[LICENSE](LICENSE)). It comes with no warranty. Writing to a drive erases it: check which drive you
picked.

The bundled `mke2fs` is GPLv2 and is a separate executable, not linked into RufEtch. Third-party
code, its licenses, and where its source is: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md),
also inside the app at `Contents/Resources/Licenses`.

Rufus is a project of Pete Batard, and balenaEtcher a product of balena. Windows is a trademark of
Microsoft; macOS and Apple Silicon are trademarks of Apple. These names are used only to describe
what RufEtch works with.
