import Foundation

/// Buffered, seekable reads from a file. Used by the container demuxers that macOS has no reader for.
final class ByteSource {
    private let handle: FileHandle
    let size: Int64
    private var buffer = Data()
    private var bufferStart: Int64 = 0
    private(set) var position: Int64 = 0
    private let chunk = 4 << 20

    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        size = Int64((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0)
    }

    deinit { try? handle.close() }

    var isAtEnd: Bool { position >= size }
    var remaining: Int64 { max(0, size - position) }

    func seek(to offset: Int64) { position = min(max(0, offset), size) }
    func skip(_ count: Int64) {
        let (to, overflow) = position.addingReportingOverflow(count)
        seek(to: overflow ? size : to)
    }

    /// Makes at least `count` bytes from `position` available in the buffer (fewer at end of file).
    private func fill(_ count: Int) throws {
        let have = bufferStart + Int64(buffer.count) - position
        if position >= bufferStart, have >= Int64(count) { return }
        let want = max(count, chunk)
        try handle.seek(toOffset: UInt64(position))
        buffer = try handle.read(upToCount: want) ?? Data()
        bufferStart = position
    }

    func readByte() throws -> UInt8 {
        try fill(1)
        let i = Int(position - bufferStart)
        guard i < buffer.count else { throw ByteSourceError.endOfFile }
        position += 1
        return buffer[buffer.startIndex + i]
    }

    func peekByte() throws -> UInt8? {
        try fill(1)
        let i = Int(position - bufferStart)
        return i < buffer.count ? buffer[buffer.startIndex + i] : nil
    }

    func read(_ count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        // Sizes come from the file: never allocate for more than it can hold.
        guard Int64(count) <= remaining else { throw ByteSourceError.endOfFile }
        if count > chunk {
            // Large payloads (big video frames) bypass the buffer.
            try handle.seek(toOffset: UInt64(position))
            let data = try handle.read(upToCount: count) ?? Data()
            guard data.count == count else { throw ByteSourceError.endOfFile }
            position += Int64(count)
            buffer = Data()
            return data
        }
        try fill(count)
        let i = Int(position - bufferStart)
        guard i + count <= buffer.count else { throw ByteSourceError.endOfFile }
        position += Int64(count)
        let start = buffer.startIndex + i
        return Data(buffer[start..<(start + count)])
    }
}

enum ByteSourceError: Error { case endOfFile }

/// Read helpers over an in-memory byte slice (element payloads, codec headers).
struct ByteCursor {
    let data: Data
    var offset: Int

    init(_ data: Data) {
        self.data = data
        offset = data.startIndex
    }

    var remaining: Int { data.endIndex - offset }
    var isAtEnd: Bool { offset >= data.endIndex }

    mutating func u8() -> UInt8? {
        guard offset < data.endIndex else { return nil }
        defer { offset += 1 }
        return data[offset]
    }

    mutating func bytes(_ n: Int) -> Data? {
        guard n >= 0, n <= remaining else { return nil }
        defer { offset += n }
        return Data(data[offset..<(offset + n)])
    }

    mutating func uint(_ n: Int) -> UInt64? {
        guard n >= 0, n <= remaining else { return nil }
        var v: UInt64 = 0
        for i in 0..<n { v = v << 8 | UInt64(data[offset + i]) }
        offset += n
        return v
    }

    mutating func uintLE(_ n: Int) -> UInt64? {
        guard n >= 0, n <= remaining else { return nil }
        var v: UInt64 = 0
        for i in (0..<n).reversed() { v = v << 8 | UInt64(data[offset + i]) }
        offset += n
        return v
    }
}

/// MSB-first bit reader (codec headers: VP9 frame header, AAC config, etc.).
struct BitReader {
    let data: Data
    var bit = 0

    init(_ data: Data) { self.data = data }

    var bitsLeft: Int { data.count * 8 - bit }

    mutating func read(_ n: Int) -> UInt32 {
        var v: UInt32 = 0
        for _ in 0..<n {
            let byte = bit >> 3
            let b: UInt32 = byte < data.count ? UInt32(data[data.startIndex + byte] >> (7 - UInt8(bit & 7)) & 1) : 0
            v = v << 1 | b
            bit += 1
        }
        return v
    }

    mutating func flag() -> Bool { read(1) == 1 }
}

/// MSB-first bit writer (synthesised codec configuration records).
struct BitWriter {
    private(set) var data = Data()
    private var current: UInt8 = 0
    private var used = 0

    mutating func write(_ value: UInt32, _ bits: Int) {
        for i in (0..<bits).reversed() {
            current = current << 1 | UInt8((value >> UInt32(i)) & 1)
            used += 1
            if used == 8 {
                data.append(current)
                current = 0
                used = 0
            }
        }
    }

    mutating func finish() -> Data {
        if used > 0 {
            data.append(current << UInt8(8 - used))
            current = 0
            used = 0
        }
        return data
    }
}
