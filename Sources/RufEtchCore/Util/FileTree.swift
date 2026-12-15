import Foundation

/// Directories and regular files under a root, with paths relative to it ("sources/boot.wim"),
/// sorted so parents come before children. Symbolic links and special files are skipped.
public struct FileTree: Equatable, Sendable {
    public struct File: Equatable, Sendable {
        public var path: String
        public var size: UInt64
    }

    public var directories: [String] = []
    public var files: [File] = []

    public var totalBytes: UInt64 { files.reduce(0) { $0 + $1.size } }

    public static func scan(_ root: URL) throws -> FileTree {
        var tree = FileTree()
        try walk(root, relative: "", into: &tree)
        return tree
    }

    private static func walk(_ dir: URL, relative: String, into tree: inout FileTree) throws {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        } catch {
            throw ImageError.readFailed("\(relative.isEmpty ? "." : relative): \(error.localizedDescription)")
        }
        for name in names {
            let path = relative.isEmpty ? name : relative + "/" + name
            let url = dir.appendingPathComponent(name)
            var st = stat()
            guard lstat(url.path, &st) == 0 else { throw ImageError.readFailed("\(path): \(String(cString: strerror(errno)))") }
            switch st.st_mode & S_IFMT {
            case S_IFDIR:
                tree.directories.append(path)
                try walk(url, relative: path, into: &tree)
            case S_IFREG:
                tree.files.append(File(path: path, size: UInt64(st.st_size)))
            default:
                continue
            }
        }
    }
}
