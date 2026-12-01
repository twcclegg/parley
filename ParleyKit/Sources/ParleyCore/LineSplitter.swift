import Foundation

/// Splits a byte stream into newline-terminated lines.
///
/// Each byte is looked at once, however long a line grows: a message with images can be
/// several megabytes, arriving in chunks of a few kilobytes.
public struct LineSplitter: Sendable {
    private var buffer = Data()

    public init() {}

    /// Adds a chunk and returns the lines it completes, without their newlines.
    public mutating func append(_ chunk: Data) -> [Data] {
        let newlines = Self.newlineOffsets(in: chunk)
        guard let firstNewline = newlines.first else {
            buffer.append(chunk)
            return []
        }
        let bytes = Data(chunk)          // offsets from 0, whatever the chunk's indices
        var lines: [Data] = []
        // The first line is whatever was waiting plus the start of this chunk.
        var first = buffer
        first.append(bytes[0..<firstNewline])
        lines.append(first)
        var start = firstNewline + 1
        for next in newlines.dropFirst() {
            lines.append(bytes.subdata(in: start..<next))
            start = next + 1
        }
        buffer = bytes.subdata(in: start..<bytes.count)
        return lines
    }

    /// Where the newlines are, found with memchr: fast even in an unoptimised build.
    private static func newlineOffsets(in chunk: Data) -> [Int] {
        chunk.withUnsafeBytes { raw -> [Int] in
            guard let base = raw.baseAddress else { return [] }
            var offsets: [Int] = []
            var position = 0
            while position < raw.count, let hit = memchr(base + position, 0x0A, raw.count - position) {
                let offset = base.distance(to: UnsafeRawPointer(hit))
                offsets.append(offset)
                position = offset + 1
            }
            return offsets
        }
    }

    public mutating func reset() {
        buffer = Data()
    }
}
