import Foundation

/// EBML (Matroska) element encoding.
enum EBMLWriter {
    static func id(_ v: UInt32) -> Data {
        var d = Data()
        var started = false
        for shift in stride(from: 24, through: 0, by: -8) {
            let b = UInt8(v >> UInt32(shift) & 0xFF)
            if b != 0 || started { d.append(b); started = true }
        }
        return d
    }

    /// Shortest variable-length size. `minLength` forces a wider encoding (for sizes patched later).
    static func vint(_ v: UInt64, minLength: Int = 1) -> Data {
        var len = max(1, minLength)
        while len < 8 && v >= (UInt64(1) << (7 * UInt64(len))) - 1 { len += 1 }
        var d = Data(count: len)
        for i in 0..<len { d[i] = UInt8(v >> (8 * UInt64(len - 1 - i)) & 0xFF) }
        d[0] |= UInt8(0x80 >> (len - 1))
        return d
    }

    static func header(_ id: UInt32, size: Int) -> Data { Self.id(id) + vint(UInt64(size)) }
    static func element(_ id: UInt32, _ payload: Data) -> Data { header(id, size: payload.count) + payload }
    static func master(_ id: UInt32, _ children: [Data]) -> Data { element(id, children.reduce(Data(), +)) }

    static func uint(_ id: UInt32, _ v: UInt64) -> Data {
        var d = Data()
        var started = false
        for shift in stride(from: 56, through: 0, by: -8) {
            let b = UInt8(v >> UInt64(shift) & 0xFF)
            if b != 0 || started || shift == 0 { d.append(b); started = true }
        }
        return element(id, d)
    }

    static func sint(_ id: UInt32, _ v: Int64) -> Data {
        var n = 8
        while n > 1 {
            let limit = Int64(1) << (8 * (n - 1) - 1)
            if v >= -limit && v < limit { n -= 1 } else { break }
        }
        let bytes = withUnsafeBytes(of: v.bigEndian) { Data($0) }
        return element(id, bytes.suffix(n))
    }

    static func float(_ id: UInt32, _ v: Double) -> Data {
        element(id, withUnsafeBytes(of: v.bitPattern.bigEndian) { Data($0) })
    }

    static func string(_ id: UInt32, _ s: String) -> Data { element(id, Data(s.utf8)) }

    /// A Void element occupying exactly `total` bytes (≥ 2).
    static func void(total: Int) -> Data {
        precondition(total >= 2)
        // 1-byte ID; the size is 1 byte up to 126, otherwise 8 bytes.
        if total - 2 <= 126 { return Data([0xEC]) + vint(UInt64(total - 2)) + Data(count: total - 2) }
        return Data([0xEC]) + vint(UInt64(total - 9), minLength: 8) + Data(count: total - 9)
    }
}

/// Sequential file output with a write buffer, plus in-place patching of bytes already written.
final class OutputFile {
    private let handle: FileHandle
    private var buffer = Data()
    private let capacity = 1 << 20
    /// Bytes written so far (including buffered ones).
    private(set) var position: Int64 = 0

    init(url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw TranscodeError.outputNotWritable(folder: url.deletingLastPathComponent())
        }
        handle = try FileHandle(forWritingTo: url)
        buffer.reserveCapacity(capacity)
    }

    deinit { try? handle.close() }

    func write(_ d: Data) throws {
        if buffer.count + d.count > capacity {
            try flush()
            if d.count >= capacity {
                try handle.write(contentsOf: d)
                position += Int64(d.count)
                return
            }
        }
        buffer.append(d)
        position += Int64(d.count)
    }

    func flush() throws {
        guard !buffer.isEmpty else { return }
        try handle.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    /// Overwrites bytes at `offset` (which must already have been written).
    func patch(at offset: Int64, _ d: Data) throws {
        try flush()
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: d)
        try handle.seekToEnd()
    }

    func close() throws {
        try flush()
        try handle.synchronize()
        try handle.close()
    }
}
