import Foundation

/// A bootable ISO that is not a Windows installer, read with `IsoFileSystem`: what ISO mode (copying its
/// files to FAT32) needs to know. Mostly Linux; any ISO with UEFI loaders in EFI/BOOT can work.
public struct LinuxMedia: Equatable, Sendable {
    public var volumeLabel: String
    /// The first line of .disk/info (Ubuntu, Debian, Mint), else the volume label.
    public var displayName: String
    /// UEFI loaders as spelled on the ISO, e.g. "EFI/boot/bootx64.efi".
    public var efiLoaders: [String]
    /// How persistence works with this ISO; nil when RufEtch cannot add it.
    public var persistence: PersistencePlan.Style?
    public var totalBytes: UInt64
    public var fileCount: Int
    /// Why ISO mode cannot be used; nil when it can.
    public var isoModeBlocker: String?
    /// Links that are not copied (FAT32 has no links): links to directories, dangling links.
    public var skippedLinks: [String]

    /// Room the files need on FAT32: 10 % more for cluster slack (Rufus' PROJECTED_SIZE_RATIO), plus directories.
    public var requiredBytes: UInt64 { totalBytes + totalBytes / 10 + (32 << 20) }

    static let menuNames: Set<String> = ["grub.cfg", "loopback.cfg"]
    static let configLimit: UInt64 = 1 << 20
    /// For all configuration files together: a crafted ISO can list thousands that share one extent.
    static let configBudgetBytes: UInt64 = 16 << 20
    static let configBudgetFiles = 1_000

    public static func inspect(_ iso: IsoFileSystem) throws -> LinuxMedia {
        let loaders = iso.tree.files.filter { file in
            let path = file.path.lowercased()
            // Rufus: a tiny bootx64.efi is a broken link left on the ISO (Linux Mint 21.2).
            return path.hasPrefix("efi/boot/boot") && path.hasSuffix(".efi") && !path.dropFirst(9).contains("/")
                && file.size >= 256
        }.map(\.path)
        let oversized = iso.tree.files.filter { $0.size > FAT32.maxFileSize }.map(\.path)
        return LinuxMedia(
            volumeLabel: iso.volumeLabel, displayName: displayName(iso), efiLoaders: loaders,
            persistence: try persistenceStyle(iso), totalBytes: iso.tree.totalBytes, fileCount: iso.tree.files.count,
            isoModeBlocker: blocker(loaders: loaders, oversized: oversized, directories: iso.tree.directories,
                                    files: iso.tree.files.map(\.path)),
            skippedLinks: iso.skippedLinks)
    }

    static func blocker(loaders: [String], oversized: [String], directories: [String], files: [String]) -> String? {
        if loaders.isEmpty {
            return "This ISO has no UEFI boot files in EFI/BOOT, so a copy of its files would not start. Write it as an image."
        }
        if let big = oversized.first {
            return "\(big) is larger than 4 GB, which FAT32 cannot hold. Write the ISO as an image."
        }
        let dirs = directories.map { $0.lowercased() }
        // Rufus writes these only as images: Proxmox, Manjaro (.miso) and Pop!_OS.
        if dirs.contains("proxmox") || files.contains(where: { $0.lowercased() == ".miso" })
            || dirs.contains(where: { $0.hasPrefix("casper") && $0.contains("pop-os") }) {
            return "This ISO only starts when written as an image."
        }
        // Else the copy would fail late, with "File exists".
        var seen: [String: String] = [:]
        for path in directories + files {
            if let other = seen.updateValue(path, forKey: path.lowercased()) {
                return "\(other) and \(path) differ only in case, which FAT32 cannot tell apart. Write the ISO as an image."
            }
        }
        return nil
    }

    /// live-boot when a GRUB entry boots with "boot=live"; casper when the ISO has a casper directory.
    /// Offered only when RufEtch can add the option to the GRUB menus.
    static func persistenceStyle(_ iso: IsoFileSystem) throws -> PersistencePlan.Style? {
        let menus = try grubMenus(iso).map(\.text)
        if menus.contains(where: { BootConfigPatcher.addPersistence($0, style: .liveBoot) != nil }) { return .liveBoot }
        if iso.tree.directories.contains(where: { !$0.contains("/") && $0.lowercased().hasPrefix("casper") }),
           menus.contains(where: { BootConfigPatcher.addPersistence($0, style: .casper) != nil }) { return .casper }
        return nil
    }

    static func grubMenus(_ iso: IsoFileSystem) throws -> [(path: String, text: String)] {
        try configFiles(iso) { menuNames.contains(($0 as NSString).lastPathComponent) }
    }

    /// UTF-8 text files of at most `configLimit` bytes whose lowercased path passes `wanted`, read within
    /// one budget for all of them.
    static func configFiles(_ iso: IsoFileSystem, bytes: UInt64 = configBudgetBytes, files: Int = configBudgetFiles,
                            where wanted: (String) -> Bool) throws -> [(path: String, text: String)] {
        var bytesLeft = bytes
        var filesLeft = files
        var result: [(path: String, text: String)] = []
        for file in iso.tree.files where file.size <= configLimit && wanted(file.path.lowercased()) {
            guard filesLeft > 0, file.size <= bytesLeft else { throw IsoFileSystemError.tooLarge("boot configuration files") }
            filesLeft -= 1
            bytesLeft -= file.size
            if let text = String(data: try iso.contents(file.path), encoding: .utf8) { result.append((file.path, text)) }
        }
        return result
    }

    static func displayName(_ iso: IsoFileSystem) -> String {
        if let info = iso.file(".disk/info"), info.size <= 4096, let data = try? iso.contents(info.path),
           let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first {
            let text = line.trimmingCharacters(in: .whitespaces)
            if !text.isEmpty { return String(text.prefix(80)) }
        }
        return iso.volumeLabel.isEmpty ? "ISO image" : iso.volumeLabel
    }

    /// Boot menus to write instead of the ISO's: the persistence option added to the GRUB menus, and label
    /// lookups pointed at `usbLabel` in every *.cfg and loader/entries/*.conf (Rufus' list).
    public func patchedConfigs(_ iso: IsoFileSystem, usbLabel: String,
                               persistence: PersistencePlan.Style?) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let configs = try Self.configFiles(iso) { path in
            let name = (path as NSString).lastPathComponent
            return Self.menuNames.contains(name) || name.hasSuffix(".cfg")
                || (path.hasPrefix("loader/entries/") && name.hasSuffix(".conf"))
        }
        for (path, original) in configs {
            let isMenu = Self.menuNames.contains((path.lowercased() as NSString).lastPathComponent)
            var text = original
            if isMenu, let persistence, let patched = BootConfigPatcher.addPersistence(text, style: persistence) {
                text = patched
            }
            if let patched = BootConfigPatcher.replaceLabel(text, isoLabel: volumeLabel, usbLabel: usbLabel) {
                text = patched
            }
            if text != original { result[path] = Data(text.utf8) }
        }
        return result
    }
}
