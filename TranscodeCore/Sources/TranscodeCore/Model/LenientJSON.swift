import Foundation

/// A minimal JSON tree used to merge partial documents over defaults so that presets and
/// persisted queues written by older/newer versions still decode.
public enum JSONValue: Codable, Sendable, Hashable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    /// Recursively overlays `other` on top of `self`. Objects merge key-by-key; everything else is replaced.
    public func merged(with other: JSONValue) -> JSONValue {
        switch (self, other) {
        case (.object(let base), .object(let top)):
            var result = base
            for (k, v) in top {
                result[k] = base[k].map { $0.merged(with: v) } ?? v
            }
            return .object(result)
        case (_, .null):
            return self
        default:
            return other
        }
    }
}

public enum LenientJSON {
    /// Decodes `type`, filling any missing keys from `defaults`.
    public static func decode<T: Codable>(_ type: T.Type, from data: Data, defaults: T) throws -> T {
        let top = try JSONDecoder().decode(JSONValue.self, from: data)
        return try decode(type, from: top, defaults: defaults)
    }

    public static func decode<T: Codable>(_ type: T.Type, from value: JSONValue, defaults: T) throws -> T {
        let base = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(defaults))
        let merged = base.merged(with: value)
        return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(merged))
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(T.self, from: data)
    }
}

