# Security

RufEtch writes raw disks, so it runs code as root. This page explains how that is contained, what
is not solved yet, and how to report a problem.

## Reporting a vulnerability

Please use GitHub's **private vulnerability reporting**: Security tab → *Report a vulnerability*.
Do not open a public issue. You will get a reply within a few days. Only the latest release is
supported.

## Design

**Privilege separation**
- The app runs as the user.
- Root work is done by `rufetch-helper`, which macOS starts through the administrator prompt for
  one job at a time. It exits when the job ends.

**Helper start-up**
- The app listens on a Unix socket in the user's private temp directory (mode 0600). It accepts
  only a peer running as root.
- The helper refuses a socket path that is a symlink.
- The helper checks that the process it connected to is the `RufEtch` executable in its own
  bundle.

**No user paths for root**
- The app opens the image itself and passes the open descriptor over the socket (`SCM_RIGHTS`).
- The job description carries no file path that root would open.
- For installers and formats, the helper writes only the partition table, empty file systems and
  boot code.
  - exFAT and ext4 are first made in a file in root's private temporary directory: by macOS'
    `newfs_exfat` on that file attached with hdiutil (never mounted), and by the bundled `mke2fs`.
  - Only that file's data is then copied to the drive.
  - The installer files are read and copied by the app, as the user.

**Drive checks, in the helper**
- Refused right before writing, whatever the app asks: system disks, internal disks, synthesized
  APFS containers, disk images, read-only media, the drive holding the source image, and drives
  that are too small.
- Identity (BSD name, media name, size, DiskArbitration appearance time) is re-checked before
  each write step.
- The new partition's offset and size are checked before it is used.

**Mount blocking**
- While the helper works, DiskArbitration mounts on the target are refused. This stops Finder or
  other apps from using a half-written drive.

**Untrusted input**
- Images, archives, ISOs and WIM files are treated as hostile:
  - bounds and overflow checks;
  - size caps;
  - an XML parser that refuses DTDs and entities and limits depth and size;
  - ZIP CRC checks;
  - strict handling of unsupported formats.
  - ISO 9660 images are read by RufEtch's own parser and never mounted, because macOS' cd9660
    driver can hang in the kernel on some Rock Ridge entries. The parser checks every record and
    caps directory size, entry count, depth, continuation areas and symbolic-link hops. It also
    refuses directory loops.
    - It refuses file names that contain NUL.
    - It caps the total bytes read from directories (256 MiB) and from Rock Ridge continuation
      areas (64 MiB).
  - Boot configuration files are read within one total budget: 16 MiB and 1,000 files.

**Descriptor hygiene**
- Every file and socket is opened close-on-exec, so tools started by RufEtch do not inherit them.

## Known limitations

These are open, not hidden:

1. **No Apple Developer ID yet.**
   - The app is ad-hoc signed and not notarized, so Gatekeeper asks for confirmation on first
     launch.
   - macOS ties Full Disk Access to the exact build, so it must be granted again after each
     update.
   - Fixing both needs a paid Developer ID, which is planned.
2. **The administrator prompt goes through `osascript`**, as balenaEtcher's does.
   - The prompt cannot show a verified app identity.
   - Malware already running as your user could modify the app bundle and swap the helper before
     you enter the password.
   - Apple's recommended model, a signed privileged helper via `SMAppService`, needs a Developer
     ID and will replace this.
3. **Raw image writing decompresses as root.**
   - When writing a disk image, the helper decompresses it (gzip, bzip2, xz, zip) while writing.
   - Those parsers are memory-safe Swift with bounds checks around system libraries (zlib, bzip2,
     Compression), but they still process untrusted data as root.
   - Moving decompression to the unprivileged app is planned.
4. **Kernel-level hangs cannot be cancelled.**
   - If a drive stops responding inside the kernel, the helper may not be able to stop until the
     drive is unplugged.
5. **mke2fs runs as root.**
   - It is e2fsprogs' C code, built with the app.
   - It only reads a directory and writes a file that the helper created in its private
     temporary directory, never the drive or your files.

## What RufEtch does not do

- No telemetry, analytics or network access.
- No background daemons, launch agents or kernel extensions.
- No reading of your files. Full Disk Access is needed only because macOS gates raw access to
  removable drives behind it.
