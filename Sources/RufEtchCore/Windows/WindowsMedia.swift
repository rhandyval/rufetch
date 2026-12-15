import Foundation

public enum WindowsArchitecture: String, Codable, Sendable {
    case x86, x64, arm, arm64

    init?(wimArch: Int) {
        switch wimArch {
        case 0: self = .x86
        case 5: self = .arm
        case 9: self = .x64
        case 12: self = .arm64
        default: return nil
        }
    }

    /// `processorArchitecture` in an answer file.
    public var unattendName: String {
        switch self {
        case .x86: return "x86"
        case .x64: return "amd64"
        case .arm: return "arm"
        case .arm64: return "arm64"
        }
    }

    /// Legacy BIOS boot exists only on PCs.
    public var supportsBIOS: Bool { self == .x86 || self == .x64 }
}

public enum WindowsMediaError: Error, Equatable, CustomStringConvertible {
    case dualArchitecture

    public var description: String {
        "Dual-architecture Windows media (x86 + x64 on one ISO) is not supported yet. Use a single-architecture ISO."
    }
}

public enum FAT32 {
    /// Largest file FAT32 can hold.
    public static let maxFileSize: UInt64 = 0xFFFF_FFFF

    /// A volume label `newfs_msdos` accepts: upper case, at most 11 of A–Z, 0–9, "_" and "-".
    public static func label(from name: String, fallback: String = "WINDOWS") -> String {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        let mapped = String(name.uppercased().map { allowed.contains($0) ? $0 : "_" }.prefix(11))
        return mapped.allSatisfy { $0 == "_" } ? fallback : mapped
    }
}

/// A Windows installation ISO, as seen through its mounted file system.
public struct WindowsMedia: Equatable, Sendable {
    public enum Family: Equatable, Sendable { case windows11, windows10, server, older, unknown }

    public var family: Family
    public var build: Int?
    public var architecture: WindowsArchitecture
    public var defaultLanguage: String?
    public var editions: [String]
    /// "sources/install.wim" or "sources/install.esd", spelled as on the media.
    public var installImage: String
    public var installImageSize: UInt64
    public var totalBytes: UInt64
    public var fileCount: Int
    /// Files over FAT32's limit other than a splittable install.wim.
    public var oversizedFiles: [String]
    public var volumeName: String
    public var hasBIOSBoot: Bool
    public var hasUEFIBoot: Bool

    public var needsSplit: Bool {
        installImageSize > FAT32.maxFileSize && installImage.lowercased().hasSuffix(".wim")
    }

    public var fitsOnFAT32: Bool { oversizedFiles.isEmpty }

    /// Space the drive needs: every file plus room for directories and split-WIM tables.
    public var requiredBytes: UInt64 { totalBytes + (64 << 20) }

    public var displayName: String {
        switch family {
        case .windows11: return "Windows 11"
        case .windows10: return "Windows 10"
        case .server: return "Windows Server"
        case .older, .unknown: return "Windows"
        }
    }

    /// Nil when `root` does not hold a Windows installer.
    public static func inspect(root: URL) throws -> WindowsMedia? {
        let tree = try FileTree.scan(root)
        func file(_ path: String) -> FileTree.File? { tree.files.first { $0.path.lowercased() == path } }
        for arch in ["x64", "x86"] where ["wim", "esd", "swm"].contains(where: { file("\(arch)/sources/install.\($0)") != nil }) {
            throw WindowsMediaError.dualArchitecture
        }
        guard let image = file("sources/install.wim") ?? file("sources/install.esd") ?? file("sources/install.swm") else { return nil }
        let loaders = tree.files.map { $0.path.lowercased() }.filter {
            $0.hasPrefix("efi/boot/boot") && $0.hasSuffix(".efi") && !$0.dropFirst(9).contains("/")
        }
        let hasBIOS = file("bootmgr") != nil
        guard hasBIOS || !loaders.isEmpty else { return nil }

        let images = (try? WimFile(path: root.appendingPathComponent(image.path).path).images()) ?? []
        let first = images.first
        let family: Family
        switch (first?.majorVersion, first?.build) {
        case _ where first?.editionID?.lowercased().hasPrefix("server") == true: family = .server
        case (10?, let build?) where build >= 22000: family = .windows11
        case (10?, _): family = .windows10
        case (let major?, _) where major < 10: family = .older
        default: family = .unknown
        }
        let wimIsSplittable = image.path.lowercased().hasSuffix(".wim")
        let oversized = tree.files.filter {
            $0.size > FAT32.maxFileSize && !($0.path == image.path && wimIsSplittable)
        }.map(\.path)
        return WindowsMedia(
            family: family,
            build: first?.build,
            architecture: first?.architecture.flatMap(WindowsArchitecture.init(wimArch:)) ?? architecture(fromLoaders: loaders),
            defaultLanguage: first?.defaultLanguage,
            editions: images.map(\.name),
            installImage: image.path,
            installImageSize: image.size,
            totalBytes: tree.totalBytes,
            fileCount: tree.files.count,
            oversizedFiles: oversized,
            volumeName: (try? root.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? "",
            hasBIOSBoot: hasBIOS,
            hasUEFIBoot: !loaders.isEmpty)
    }

    static func architecture(fromLoaders loaders: [String]) -> WindowsArchitecture {
        if loaders.contains(where: { $0.hasSuffix("bootaa64.efi") }) { return .arm64 }
        if loaders.contains(where: { $0.hasSuffix("bootx64.efi") }) { return .x64 }
        if loaders.contains(where: { $0.hasSuffix("bootia32.efi") }) { return .x86 }
        return .x64
    }
}
