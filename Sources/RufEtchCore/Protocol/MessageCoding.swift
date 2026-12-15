import Foundation

/// Splits a byte stream into newline-terminated messages.
public struct LineFramer {
    public static let maxLineLength = 1 << 20
    public private(set) var overflowed = false
    private var buffer = Data()

    public init() {}

    /// Appends received bytes and returns every complete line (without "\n").
    public mutating func append(_ data: Data) -> [Data] {
        buffer.append(data)
        var lines: [Data] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<newline])
            if !line.isEmpty { lines.append(line) }
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        if buffer.count > LineFramer.maxLineLength { overflowed = true; buffer.removeAll() }
        return lines
    }
}

/// JSON-per-line encoding shared by app and helper.
public enum MessageCoding {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        var data = try JSONEncoder().encode(value)
        data.append(0x0A)
        return data
    }

    public static func decode<T: Decodable>(_ type: T.Type, from line: Data) throws -> T {
        try JSONDecoder().decode(type, from: line)
    }
}
