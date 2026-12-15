import Foundation

public enum DiskImagesError: Error, Equatable, CustomStringConvertible {
    case unreadableInfo(String)

    public var description: String {
        switch self {
        case .unreadableInfo(let detail): return "Could not list the attached disk images (\(detail))."
        }
    }
}

/// Disk images attached with hdiutil, found by image path. macOS hands a disk number out again as soon
/// as it is freed, so a number alone may name another disk by the time it is used.
public enum DiskImages {
    /// Whole-disk dev-entry ("/dev/disk7") of the attached image at `imagePath`, nil when it is not attached.
    public static func device(ofImage imagePath: String) throws -> String? {
        var failure = ""
        // hdiutil info fails now and then while other images are attached or detached.
        for attempt in 0..<3 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.5) }
            switch try? Subprocess.run("/usr/bin/hdiutil", ["info", "-plist"], timeout: 60) {
            case .exited(0, let stdout, _)?:
                do { return try device(ofImage: imagePath, infoPlist: Data(stdout.utf8)) } catch {
                    failure = "\(error)"
                }
            case .exited(let status, let stdout, let stderr)?:
                let text = Subprocess.combined(stdout: stdout, stderr: stderr).trimmingCharacters(in: .whitespacesAndNewlines)
                failure = text.isEmpty ? "hdiutil failed (\(status))" : text
            case .timedOut?: failure = "hdiutil timed out"
            case nil: failure = "could not run hdiutil"
            }
        }
        throw DiskImagesError.unreadableInfo(failure)
    }

    /// The same, from `hdiutil info -plist` output.
    static func device(ofImage imagePath: String, infoPlist: Data) throws -> String? {
        guard let plist = try? PropertyListSerialization.propertyList(from: infoPlist, format: nil) as? [String: Any] else {
            throw DiskImagesError.unreadableInfo("unexpected hdiutil output")
        }
        let wanted = realPath(imagePath)
        for image in plist["images"] as? [[String: Any]] ?? [] {
            guard let path = image["image-path"] as? String, realPath(path) == wanted else { continue }
            let entities = image["system-entities"] as? [[String: Any]] ?? []
            return entities.lazy.compactMap { $0["dev-entry"] as? String }
                .first { $0.range(of: #"^/dev/disk\d+$"#, options: .regularExpression) != nil }
        }
        return nil
    }

    /// `path` with symlinks resolved (hdiutil lists real paths), or as given when it does not exist.
    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
