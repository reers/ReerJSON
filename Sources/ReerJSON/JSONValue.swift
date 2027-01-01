import Foundation
import yyjson

/// A read-only view into a parsed document. Any child, container or iterator
/// keeps the entire document alive, including the input for in-place parsing.
public struct JSONValue: @unchecked Sendable, CustomStringConvertible {
    private final class Owner: Sendable {
        let document: JSONDocument
        init(_ document: consuming JSONDocument) { self.document = document }
    }

    private let owner: Owner
    let node: JSON

    init(_ document: consuming JSONDocument) {
        node = document.root
        owner = Owner(document)
    }

    fileprivate init(_ child: JSON, in parent: Self) {
        owner = parent.owner
        node = child
    }

    public init(data: Data, options: JSONReadOptions = []) throws {
        self.init(try JSONDocument(data: data, options: options))
    }

    public init(string: String, options: JSONReadOptions = []) throws {
        self.init(try JSONDocument(string: string, options: options))
    }

    /// Consumes data. See JSONDocument.init(parsingInPlace:options:).
    public static func parseInPlace(consuming data: inout Data, options: JSONReadOptions = []) throws -> Self {
        Self(try JSONDocument(parsingInPlace: &data, options: options))
    }

    public var isNull: Bool { node.isNull }
    public var bool: Bool? { node.bool }
    public var string: String? { node.string }
    /// The pointer is borrowed. Keep the value alive during use with withExtendedLifetime.
    /// Use string for text containing embedded NULs.
    public var cString: UnsafePointer<CChar>? { yyjson_get_str(node.pointer) }
    /// Exact integer access. Floating-point tokens and out-of-range integers return nil.
    public var int64: Int64? { node.storedInteger() }
    public var uint64: UInt64? { node.storedInteger() }
    /// A floating-point approximation, including for raw numeric tokens.
    public var number: Double? { node.number }

    public var object: JSONObject? { node.isObject ? JSONObject(base: self) : nil }
    public var array: JSONArray? { node.isArray ? JSONArray(base: self) : nil }

    public subscript(key: String) -> Self? {
        guard let child = node.member(key) else { return nil }
        return Self(child, in: self)
    }

    public subscript(index: Int) -> Self? {
        guard let child = node.element(index) else { return nil }
        return Self(child, in: self)
    }

    /// Serialize this subtree. Sorting preserves source order and borrows string storage.
    public func data(options: JSONWriteOptions = []) throws -> Data {
        try withExtendedLifetime(owner) {
            func write(_ root: UnsafeMutablePointer<yyjson_val>) throws -> Data {
                var size = 0
                var error = yyjson_write_err()
                guard let output = yyjson_val_write_opts(root, options.flags, nil, &size, &error) else {
                    throw JSONError(error)
                }
                return Data(bytesNoCopy: output, count: size, deallocator: .free)
            }
            let root = node.pointer!
            if options.contains(.sortedKeys), node.isArray || node.isObject {
                return try withSortedKeys(root, write)
            }
            return try write(root)
        }
    }

    /// Single-line JSON with spaces after separators. Let yyjson handle escaping,
    /// raw numbers and deep nesting without a second recursive renderer.
    public var description: String {
        guard let compact = try? data(options: [.allowInfAndNaN, .allowInvalidUnicode]) else { return "null" }
        var spaced = [UInt8]()
        spaced.reserveCapacity(compact.count)
        var quoted = false
        var escaped = false
        compact.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for byte in bytes {
                spaced.append(byte)
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted.toggle() }
                else if !quoted && (byte == 44 || byte == 58) { spaced.append(32) }
            }
        }
        return String(decoding: spaced, as: UTF8.self)
    }
}

/// Object members iterate in input order, including repeated keys.
public struct JSONObject: Sequence, Sendable, CustomStringConvertible {
    let base: JSONValue
    public var count: Int { base.node.count }
    public var isEmpty: Bool { count == 0 }
    public var description: String { base.description }
    public subscript(key: String) -> JSONValue? { base[key] }
    public func contains(_ key: String) -> Bool { base.node.member(key) != nil }
    public var keys: [String] {
        var names = [String]()
        names.reserveCapacity(count)
        base.node.members { key, _ in names.append(key.string!) }
        return names
    }

    public func makeIterator() -> JSONObjectIterator {
        JSONObjectIterator(parent: base, cursor: yyjson_obj_iter_with(base.node.pointer))
    }
}

public struct JSONObjectIterator: IteratorProtocol {
    fileprivate let parent: JSONValue
    fileprivate var cursor: yyjson_obj_iter

    public mutating func next() -> (key: String, value: JSONValue)? {
        guard let key = yyjson_obj_iter_next(&cursor) else { return nil }
        let child = JSON(pointer: yyjson_obj_iter_get_val(key))
        return (JSON(pointer: key).string!, JSONValue(child, in: parent))
    }
}

/// Prefer iteration over repeated indexed access for arrays of containers.
public struct JSONArray: Sequence, Sendable, CustomStringConvertible {
    let base: JSONValue
    public var count: Int { base.node.count }
    public var isEmpty: Bool { count == 0 }
    public var description: String { base.description }
    public subscript(index: Int) -> JSONValue? { base[index] }

    public func makeIterator() -> JSONArrayIterator {
        JSONArrayIterator(parent: base, cursor: yyjson_arr_iter_with(base.node.pointer))
    }
}

public struct JSONArrayIterator: IteratorProtocol {
    fileprivate let parent: JSONValue
    fileprivate var cursor: yyjson_arr_iter

    public mutating func next() -> JSONValue? {
        guard let child = yyjson_arr_iter_next(&cursor) else { return nil }
        return JSONValue(JSON(pointer: child), in: parent)
    }
}
