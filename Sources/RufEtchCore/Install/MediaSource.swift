import Foundation

/// Where the files to copy come from: a mounted volume (Windows ISOs, which keep their files in UDF)
/// or an ISO image read directly (`IsoFileSystem`).
public protocol MediaSource: Sendable {
    /// Every directory and regular file to copy, parents first.
    func scan() throws -> FileTree
    /// Opens one file of `scan()`.
    func open(_ path: String) throws -> ImageReader
    /// The file as a path on this Mac, for tools that need one (the WIM splitter); nil inside an image.
    func localPath(_ path: String) -> String?
}

/// Files under a directory, e.g. a mounted Windows ISO.
public struct DirectorySource: MediaSource {
    public let root: URL

    public init(root: URL) { self.root = root }

    public func scan() throws -> FileTree { try FileTree.scan(root) }

    public func open(_ path: String) throws -> ImageReader {
        try FileImageReader(path: root.appendingPathComponent(path).path, noCache: true)
    }

    public func localPath(_ path: String) -> String? { root.appendingPathComponent(path).path }
}

extension IsoFileSystem: MediaSource {
    public func scan() throws -> FileTree { tree }
    public func localPath(_ path: String) -> String? { nil }
}
