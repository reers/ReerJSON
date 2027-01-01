import Foundation
import yyjson

/// Walks the input once. Validation uses the same type, key and numeric checks
/// while skipping all punctuation, escaping and formatting.
struct ObjectWriter {
    typealias Serialization = ReerJSONSerialization
    private let format: JSONWriteOptions
    private let indent: Int
    private let validating: Bool
    private var output: _RawEncodeBuffer

    static func run(_ input: Any, options: Serialization.WritingOptions, validating: Bool) throws -> Data {
        let format = options.format
        return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 512) { storage in
            var writer = ObjectWriter(
                format: format,
                indent: format.contains(.indentationTwoSpaces) ? 2 : (format.contains(.prettyPrinted) ? 4 : 0),
                validating: validating,
                output: _RawEncodeBuffer(stackBuffer: storage.baseAddress!, capacity: storage.count,
                                         escapeSlashes: format.contains(.escapeSlashes), uppercaseEscapes: true)
            )
            defer { writer.output.deallocate() }
            if let native = input as? NativeContainer {
                try native.emit(to: &writer, depth: 0)
            } else {
                let root = input as AnyObject
                guard options.contains(.fragmentsAllowed) || root is NSDictionary || root is NSArray else {
                    if root is NSString || root is NSNumber || root is NSNull { throw Serialization.invalidRoot }
                    throw Serialization.invalidObject
                }
                try writer.visit(root, depth: 0)
            }
            if format.contains(.newlineAtEnd) { writer.output.writeByte(UInt8(ascii: "\n")) }
            return writer.output.finishData()
        }
    }

    private mutating func visit(_ item: AnyObject, depth: Int) throws {
        if let text = item as? NSString {
            if !validating { quote(text) }
        } else if let number = item as? NSNumber {
            try write(number)
        } else if let array = item as? NSArray {
            try visitArray(array, depth: depth)
        } else {
            try visitObjectOrNull(item, depth: depth)
        }
    }

    private mutating func visitObjectOrNull(_ item: AnyObject, depth: Int) throws {
        if item is NSNull {
            if !validating { output.writeNull() }
            return
        }
        guard depth < Serialization.depthLimit, let object = item as? NSDictionary else {
            throw Serialization.invalidObject
        }
        if !validating { output.writeByte(UInt8(ascii: "{")) }
        try members(object, depth: depth + 1)
        if !validating {
            if indent > 0, object.count > 0 { line(depth) }
            output.writeByte(UInt8(ascii: "}"))
        }
    }

    private mutating func visitArray(_ array: NSArray, depth: Int) throws {
        guard depth < Serialization.depthLimit else { throw Serialization.invalidObject }
        if !validating { output.writeByte(UInt8(ascii: "[")) }
        try elements(array, depth: depth + 1)
        if !validating {
            if indent > 0, array.count > 0 { line(depth) }
            output.writeByte(UInt8(ascii: "]"))
        }
    }

    private mutating func line(_ depth: Int) {
        guard indent > 0 else { return }
        output.writeByte(UInt8(ascii: "\n"))
        let spaces = indent * depth
        output.ensureCapacity(spaces)
        output.buffer.advanced(by: output.count).initialize(repeating: 32, count: spaces)
        output.count += spaces
    }

    private mutating func separator(_ index: Int, _ depth: Int) {
        if index > 0 { output.writeByte(UInt8(ascii: ",")) }
        if indent > 0 { line(depth) }
    }

    private mutating func elements(_ array: NSArray, depth: Int) throws {
        #if canImport(Darwin)
        // The collection retains the elements for the duration of this walk.
        defer { withExtendedLifetime(array) {} }
        let count = array.count
        guard count > 0 else { return }
        try withUnsafeTemporaryAllocation(of: UnsafeRawPointer?.self, capacity: count) { values in
            CFArrayGetValues(array, CFRange(location: 0, length: count), values.baseAddress!)
            for index in 0..<count {
                if !validating { separator(index, depth) }
                let child = Unmanaged<AnyObject>.fromOpaque(values[index]!).takeUnretainedValue()
                if let number = child as? NSNumber {
                    try write(number)
                } else if let array = child as? NSArray {
                    try visitArray(array, depth: depth)
                } else if let text = child as? NSString {
                    if !validating { quote(text) }
                } else {
                    try visitObjectOrNull(child, depth: depth)
                }
            }
        }
        #else
        for (index, child) in array.enumerated() {
            if !validating { separator(index, depth) }
            try visit(child as AnyObject, depth: depth)
        }
        #endif
    }

    private mutating func members(_ object: NSDictionary, depth: Int) throws {
        var sorted = [(key: String, value: AnyObject)]()
        if format.contains(.sortedKeys) { sorted.reserveCapacity(object.count) }
        try Self.forEachPair(object) { index, key, child in
            guard let name = key as? NSString else { throw Serialization.invalidObject }
            if format.contains(.sortedKeys) {
                sorted.append((Self.sortKey(name), child))
            } else {
                if !validating {
                    separator(index, depth)
                    quote(name)
                    colon()
                }
                try visit(child, depth: depth)
            }
        }
        if !sorted.isEmpty {
            sorted.sort { $0.key < $1.key }
            for (index, pair) in sorted.enumerated() {
                separator(index, depth)
                quote(pair.key)
                colon()
                try visit(pair.value, depth: depth)
            }
        }
    }

    private static func sortKey(_ name: NSString) -> String {
        #if canImport(Darwin)
        // Bridge short names directly. For longer ASCII keys, make a native
        // string once instead of repeatedly bridging during comparisons.
        let length = name.length
        if length <= 8 { return name as String }
        let ascii = CFStringBuiltInEncodings.ASCII.rawValue
        if let start = CFStringGetCStringPtr(name, ascii) {
            let bytes = UnsafeRawPointer(start).assumingMemoryBound(to: UInt8.self)
            return String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)
        }
        if length <= 15 {
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16) { storage in
                let range = CFRange(location: 0, length: length)
                guard CFStringGetBytes(name, range, ascii, 0, false, storage.baseAddress, 16, nil) == length else {
                    return name as String
                }
                return String(decoding: storage.prefix(length), as: UTF8.self)
            }
        }
        #endif
        return name as String
    }

    private static func forEachPair(_ object: NSDictionary, _ body: (Int, AnyObject, AnyObject) throws -> Void) rethrows {
        #if canImport(Darwin)
        let count = object.count
        guard count != 0 else { return }
        defer { withExtendedLifetime(object) {} }
        try withUnsafeTemporaryAllocation(of: UnsafeRawPointer?.self, capacity: 2 * count) { slots in
            let keys = slots.baseAddress!
            let values = keys + count
            CFDictionaryGetKeysAndValues(object, keys, values)
            for index in 0..<count {
                let name = Unmanaged<AnyObject>.fromOpaque(keys[index]!).takeUnretainedValue()
                let child = Unmanaged<AnyObject>.fromOpaque(values[index]!).takeUnretainedValue()
                try body(index, name, child)
            }
        }
        #else
        for (index, pair) in object.enumerated() {
            try body(index, pair.key as AnyObject, pair.value as AnyObject)
        }
        #endif
    }

    private mutating func colon() {
        output.writeByte(UInt8(ascii: ":"))
        if indent > 0 { output.writeByte(UInt8(ascii: " ")) }
    }

    @inline(__always)
    private mutating func write(_ number: NSNumber) throws {
        if validating {
            guard number.doubleValue.isFinite else { throw Serialization.invalidObject }
            return
        }
        #if canImport(Darwin)
        let boolean = number === kCFBooleanTrue || number === kCFBooleanFalse
        #else
        let boolean = number === NSNumber(value: true) || number === NSNumber(value: false)
        #endif
        if boolean { output.writeBool(number.boolValue); return }
        switch UInt8(bitPattern: number.objCType.pointee) {
        case 99, 115, 105, 108, 113: // c s i l q
            output.writeInt64(number.int64Value)
        case 67, 83, 73, 76, 81: // C S I L Q
            output.writeUInt64(number.uint64Value)
        default:
            if let decimal = number as? NSDecimalNumber, decimal.doubleValue.isFinite {
                for byte in decimal.stringValue.utf8 { output.writeByte(byte) }
                return
            }
            try real(number.doubleValue)
        }
    }

    @inline(__always)
    private mutating func real(_ value: Double) throws {
        if !value.isFinite {
            if format.contains(.infAndNaNAsNull) { output.writeNull(); return }
            guard format.contains(.allowInfAndNaN) else { throw Serialization.invalidObject }
        }
        if validating { return }
        // Preserve yyjson's spelling for real numbers (including -0.0).
        var token = yyjson_val()
        yyjson_set_real(&token, value)
        output.ensureCapacity(40)
        let start = UnsafeMutableRawPointer(output.buffer + output.count).assumingMemoryBound(to: CChar.self)
        guard let end = yyjson_write_number(&token, start) else { throw Serialization.invalidObject }
        output.count += end - start
    }

    private mutating func quote(_ text: NSString) {
        #if canImport(Darwin)
        if let ascii = CFStringGetCStringPtr(text, CFStringBuiltInEncodings.ASCII.rawValue) {
            let bytes = UnsafeRawPointer(ascii).assumingMemoryBound(to: UInt8.self)
            output.writeQuotedUTF8(UnsafeBufferPointer(start: bytes, count: text.length))
            return
        }
        // Avoid creating a temporary Swift String for tagged or UTF-16 NSStrings.
        if !format.contains(.escapeUnicode) {
            let length = text.length
            let written = withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(1, length * 3)) { scratch in
                var size = 0
                let units = CFStringGetBytes(text, CFRange(location: 0, length: length),
                                             CFStringBuiltInEncodings.UTF8.rawValue, 0, false,
                                             scratch.baseAddress, scratch.count, &size)
                guard units == length else { return false }
                output.writeQuotedUTF8(UnsafeBufferPointer(start: scratch.baseAddress, count: size))
                return true
            }
            if written { return }
        }
        #endif
        quote(text as String)
    }

    private mutating func quote(_ text: String) {
        if !format.contains(.escapeUnicode) {
            output.writeString(text)
            return
        }
        output.writeByte(UInt8(ascii: "\""))
        // UTF-16 emits exactly the two escapes needed for supplementary scalars.
        for unit in text.utf16 {
            if unit > 127 {
                output.writeByte(UInt8(ascii: "\\"))
                output.writeByte(UInt8(ascii: "u"))
                for shift in [12, 8, 4, 0] {
                    let digit = UInt8((unit >> shift) & 15)
                    output.writeByte(digit + (digit < 10 ? 48 : 55))
                }
            } else if unit < 32 || unit == 34 || unit == 92 || (unit == 47 && output.escapeSlashes) {
                output.writeEscapedByte(UInt8(unit))
            } else {
                output.writeByte(UInt8(unit))
            }
        }
        output.writeByte(UInt8(ascii: "\""))
    }
}

// A conditional conformance lets typed arrays and string-keyed dictionaries
// stay in native storage, even when passed through Any.
private protocol NativeContainer {
    func emit(to writer: inout ObjectWriter, depth: Int) throws
}

extension Array: NativeContainer {
    fileprivate func emit(to writer: inout ObjectWriter, depth: Int) throws {
        try writer.array(self, depth)
    }
}

extension Dictionary: NativeContainer where Key == String {
    fileprivate func emit(to writer: inout ObjectWriter, depth: Int) throws {
        try writer.object(self, depth)
    }
}

private extension ObjectWriter {
    mutating func native(_ value: Any, _ depth: Int) throws {
        let type = type(of: value)
        if type == String.self {
            if !validating { quote(value as! String) }
        } else if type == Int.self {
            if !validating { output.writeInt64(Int64(value as! Int)) }
        } else if type == Bool.self {
            if !validating { output.writeBool(value as! Bool) }
        } else if type == Double.self {
            try real(value as! Double)
        } else if type == [String: Any].self {
            try object(value as! [String: Any], depth)
        } else if type == [Any].self {
            try array(value as! [Any], depth)
        } else if let container = value as? NativeContainer {
            try container.emit(to: &self, depth: depth)
        } else {
            try visit(value as AnyObject, depth: depth)
        }
    }

    mutating func array<T>(_ values: [T], _ depth: Int) throws {
        guard depth < Serialization.depthLimit else { throw Serialization.invalidObject }
        if !validating { output.writeByte(UInt8(ascii: "[")) }
        // Dispatch once per homogeneous array. A cast between identical
        // element types shares the original storage, including nested rows.
        if T.self == Double.self {
            try emitElements(values as! [Double], depth) { try $0.real($1) }
        } else if T.self == Float.self {
            try emitElements(values as! [Float], depth) { try $0.real(Double($1)) }
        } else if T.self == Int.self {
            integers(values as! [Int], depth)
        } else if T.self == Int64.self {
            integers(values as! [Int64], depth)
        } else if T.self == Int32.self {
            integers(values as! [Int32], depth)
        } else if T.self == UInt.self {
            integers(values as! [UInt], depth)
        } else if T.self == UInt64.self {
            integers(values as! [UInt64], depth)
        } else if T.self == UInt32.self {
            integers(values as! [UInt32], depth)
        } else if T.self == [Double].self {
            try emitElements(values as! [[Double]], depth) { try $0.array($1, depth + 1) }
        } else if T.self == UInt8.self {
            integers(values as! [UInt8], depth)
        } else if T.self == UInt16.self {
            integers(values as! [UInt16], depth)
        } else if T.self == Int8.self {
            integers(values as! [Int8], depth)
        } else if T.self == Int16.self {
            integers(values as! [Int16], depth)
        } else {
            try emitElements(values, depth) { try $0.native($1, depth + 1) }
        }
        if !validating {
            if !values.isEmpty { line(depth) }
            output.writeByte(UInt8(ascii: "]"))
        }
    }

    private mutating func integers<T: FixedWidthInteger>(_ values: [T], _ depth: Int) {
        guard !validating else { return }
        emitElements(values, depth) { writer, value in
            if T.isSigned { writer.output.writeInt64(Int64(value)) }
            else { writer.output.writeUInt64(UInt64(value)) }
        }
    }

    @inline(__always)
    mutating func emitElements<T>(
        _ values: [T], _ depth: Int, _ emit: (inout Self, T) throws -> Void
    ) rethrows {
        for (index, value) in values.enumerated() {
            if !validating { separator(index, depth + 1) }
            try emit(&self, value)
        }
    }

    mutating func object<T>(_ values: [String: T], _ depth: Int) throws {
        guard depth < Serialization.depthLimit else { throw Serialization.invalidObject }
        if !validating { output.writeByte(UInt8(ascii: "{")) }
        func entry(_ index: Int, _ key: String, _ value: T) throws {
            if !validating {
                separator(index, depth + 1)
                quote(key)
                colon()
            }
            try native(value, depth + 1)
        }
        if format.contains(.sortedKeys) {
            var keys = Array(values.keys)
            keys.sort()
            for (index, key) in keys.enumerated() {
                try entry(index, key, values[key]!)
            }
        } else {
            for (index, pair) in values.enumerated() { try entry(index, pair.key, pair.value) }
        }
        if !validating {
            if !values.isEmpty { line(depth) }
            output.writeByte(UInt8(ascii: "}"))
        }
    }
}
