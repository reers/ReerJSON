import Foundation
import yyjson

/// Owns a single immutable parse tree. Use withRootValue for scoped traversal
/// without reference counting, or JSONValue for nodes that can escape.
public struct JSONDocument: ~Copyable, @unchecked Sendable {
    typealias Handle = UnsafeMutablePointer<yyjson_doc>
    private let handle: Handle
    private let backing: NSData?

    var root: JSON { JSON(pointer: yyjson_doc_get_root(handle)) }
    var bytesRead: Int { yyjson_doc_get_read_size(handle) }

    deinit { yyjson_doc_free(handle) }

    public init(data: Data, options: JSONReadOptions = []) throws {
        handle = try data.withUnsafeBytes { try Self.parse($0, options) }
        backing = nil
    }

    public init(string: String, options: JSONReadOptions = []) throws {
        var source = string
        handle = try source.withUTF8 { try Self.parse(UnsafeRawBufferPointer($0), options) }
        backing = nil
    }

    // The streaming reader can transfer a completed yyjson tree directly.
    // For in-situ reads, backing owns the exact buffer containing its strings.
    init(takingOwnershipOf handle: Handle, backing: NSData? = nil) {
        self.handle = handle
        self.backing = backing
    }

    private static func parse(_ input: UnsafeRawBufferPointer, _ options: JSONReadOptions) throws -> Handle {
        guard !input.isEmpty else { throw JSONError.invalidJSON("Empty content") }
        let bytes = UnsafeMutableRawPointer(mutating: input.baseAddress!)
        return try read(bytes, input.count, options.copyingFlags)
    }

    private static func read(_ start: UnsafeMutableRawPointer, _ count: Int, _ flags: yyjson_read_flag) throws -> Handle {
        var failure = yyjson_read_err()
        let bytes = start.assumingMemoryBound(to: CChar.self)
        guard let doc = yyjson_read_opts(bytes, count, flags, nil, &failure) else {
            throw JSONError(failure)
        }
        return doc
    }

    /// Consumes the input. Strings are unescaped in the document's own buffer.
    /// Discard the input on failure as the parser may already have modified it.
    public init(parsingInPlace data: inout Data, options: JSONReadOptions = []) throws {
        let count = data.count
        guard count > 0 else { throw JSONError.invalidJSON("Empty content") }
        let flags = options.rawValue | YYJSON_READ_INSITU
        #if canImport(Darwin)
        // Force heap storage even for inline Data. Pin the exact allocation that
        // contains the parsed strings and never publish a tree if bridging copied it.
        data.append(contentsOf: repeatElement(UInt8(0), count: max(16, Int(YYJSON_PADDING_SIZE))))
        let (doc, address) = try data.withUnsafeMutableBytes { bytes in
            let start = bytes.baseAddress!
            return (try Self.read(start, count, flags), UInt(bitPattern: start))
        }
        let owner = data as NSData
        guard UInt(bitPattern: owner.bytes) == address else {
            yyjson_doc_free(doc)
            throw JSONError.invalidData("Could not retain in-place JSON storage")
        }
        handle = doc
        backing = owner
        #else
        // Corelibs Foundation can copy when bridging Data to NSData.
        guard let owner = NSMutableData(length: count + Int(YYJSON_PADDING_SIZE)) else {
            throw JSONError.invalidData("Could not allocate JSON storage")
        }
        data.copyBytes(to: owner.mutableBytes.assumingMemoryBound(to: UInt8.self), count: count)
        handle = try Self.read(owner.mutableBytes, count, flags)
        backing = owner
        #endif
        data = Data()
    }

    public borrowing func withRootValue<R>(_ body: (borrowing JSONBorrowedValue) throws -> R) throws -> R {
        try body(JSONBorrowedValue(node: root))
    }
}

// The decoder, both DOM interfaces, and Foundation conversion use the same
// length-aware string and child accessors on ReerJSON's existing JSON cursor.
extension JSON {
    var count: Int { yyjson_get_len(pointer) }

    func member(_ key: String) -> JSON? {
        var text = key
        return text.withUTF8 { bytes in
            yyjson_obj_getn(pointer, bytes.baseAddress, bytes.count).map(JSON.init(pointer:))
        }
    }

    func element(_ index: Int) -> JSON? {
        guard index >= 0, index < yyjson_arr_size(pointer) else { return nil }
        return yyjson_arr_get(pointer, index).map(JSON.init(pointer:))
    }

    func storedInteger<I: FixedWidthInteger>() -> I? {
        guard yyjson_is_int(pointer) else { return nil }
        return integer()
    }

    func members(_ visit: (JSON, JSON) throws -> Void) rethrows {
        var iter = yyjson_obj_iter_with(pointer)
        while let key = yyjson_obj_iter_next(&iter) {
            try visit(JSON(pointer: key), JSON(pointer: yyjson_obj_iter_get_val(key)))
        }
    }

    func elements(_ visit: (JSON) throws -> Void) rethrows {
        var iter = yyjson_arr_iter_with(pointer)
        while let child = yyjson_arr_iter_next(&iter) {
            try visit(JSON(pointer: child))
        }
    }
}

/// Valid only within the borrowing closure supplied by the document or parent.
public struct JSONBorrowedValue: ~Copyable, @unchecked Sendable {
    let node: JSON
    public var isNull: Bool { node.isNull }
    public var string: String? { node.string }
    /// Valid only during the borrow. Use string for text containing NUL.
    public var cString: UnsafePointer<CChar>? { yyjson_get_str(node.pointer) }
    public var bool: Bool? { node.bool }
    public var int64: Int64? { node.storedInteger() }
    public var uint64: UInt64? { node.storedInteger() }
    public var number: Double? { node.number }

    public borrowing func withArray<R>(_ body: (borrowing JSONBorrowedArray) throws -> R) rethrows -> R? {
        guard node.isArray else { return nil }
        return try body(JSONBorrowedArray(node: node))
    }

    public borrowing func withObject<R>(_ body: (borrowing JSONBorrowedObject) throws -> R) rethrows -> R? {
        guard node.isObject else { return nil }
        return try body(JSONBorrowedObject(node: node))
    }
}

public struct JSONBorrowedArray: ~Copyable, @unchecked Sendable {
    let node: JSON
    public var count: Int { node.count }
    public var isEmpty: Bool { count == 0 }

    public borrowing func withElement<R>(
        at index: Int, _ body: (borrowing JSONBorrowedValue) throws -> R
    ) rethrows -> R? {
        guard let item = node.element(index) else { return nil }
        return try body(JSONBorrowedValue(node: item))
    }

    public borrowing func forEach(_ body: (borrowing JSONBorrowedValue) throws -> Void) rethrows {
        try node.elements { try body(JSONBorrowedValue(node: $0)) }
    }
}

public struct JSONBorrowedObject: ~Copyable, @unchecked Sendable {
    let node: JSON
    public var count: Int { node.count }
    public var isEmpty: Bool { count == 0 }

    public borrowing func withValue<R>(
        forKey key: String, _ body: (borrowing JSONBorrowedValue) throws -> R
    ) rethrows -> R? {
        guard let item = node.member(key) else { return nil }
        return try body(JSONBorrowedValue(node: item))
    }

    public borrowing func forEach(_ body: (String, borrowing JSONBorrowedValue) throws -> Void) rethrows {
        try node.members { try body($0.string!, JSONBorrowedValue(node: $1)) }
    }
}
