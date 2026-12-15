import Foundation

/// What the start of an optical-disc image says about it.
public struct IsoInfo: Equatable, Sendable {
    /// ISO 9660 volume identifier, trimmed; empty for UDF-only images.
    public var volumeLabel: String
    public var hasUDF: Bool
    /// The first sector holds an MBR partition table ("isohybrid"): the image boots when written as-is.
    public var isHybrid: Bool
}

public enum IsoImage {
    /// Bytes `inspect(bytes:)` needs: volume descriptors live in sectors 16 and up.
    public static let headerLength = 24 * 2048

    /// Nil when the file is not an ISO 9660 or UDF image.
    public static func inspect(path: String) throws -> IsoInfo? {
        inspect(bytes: try FileImageReader(path: path).peek(headerLength))
    }

    public static func inspect(bytes: [UInt8]) -> IsoInfo? {
        guard bytes.count >= headerLength else { return nil }
        var label: String?
        var hasUDF = false
        for sector in 16..<24 {
            let base = sector * 2048
            let id = String(decoding: bytes[(base + 1)..<(base + 6)], as: UTF8.self)
            if id == "CD001", bytes[base] == 1, label == nil {
                label = String(decoding: bytes[(base + 40)..<(base + 72)], as: UTF8.self)
                    .trimmingCharacters(in: CharacterSet.whitespaces.union(.controlCharacters))
            }
            if id == "NSR02" || id == "NSR03" { hasUDF = true }
        }
        guard label != nil || hasUDF else { return nil }
        return IsoInfo(volumeLabel: label ?? "", hasUDF: hasUDF, isHybrid: hasPartitionTable(bytes))
    }

    private static func hasPartitionTable(_ bytes: [UInt8]) -> Bool {
        guard bytes[510] == 0x55, bytes[511] == 0xAA else { return false }
        return (0..<4).contains { i in
            let entry = 446 + i * 16
            return bytes[entry + 4] != 0 && bytes.le32(entry + 12) != 0
        }
    }
}
