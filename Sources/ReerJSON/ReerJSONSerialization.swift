import Foundation
import yyjson

/// Convert UTF-8 JSON to and from Foundation object graphs.
public enum ReerJSONSerialization {
    public struct ReadingOptions: OptionSet, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }

        public static let mutableContainers = Self(rawValue: 1)
        public static let mutableLeaves = Self(rawValue: 2)
        public static let fragmentsAllowed = Self(rawValue: 4)
        public static let json5Allowed = Self(rawValue: 8)
        @available(*, deprecated, renamed: "fragmentsAllowed")
        public static let allowFragments = fragmentsAllowed
    }

    public struct WritingOptions: OptionSet, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }

        public static let fragmentsAllowed = Self(rawValue: 1)
        public static let prettyPrinted = Self(rawValue: 2)
        public static let sortedKeys = Self(rawValue: 4)
        public static let withoutEscapingSlashes = Self(rawValue: 8)
        /// Implies pretty printing, overriding the default four-space indent.
        public static let indentationTwoSpaces = Self(rawValue: 16)
        public static let escapeUnicode = Self(rawValue: 32)
        public static let newlineAtEnd = Self(rawValue: 64)
        public static let allowInfAndNaN = Self(rawValue: 128)
        /// Takes priority over allowInfAndNaN.
        public static let infAndNaNAsNull = Self(rawValue: 256)

        var format: JSONWriteOptions {
            var result: JSONWriteOptions = contains(.withoutEscapingSlashes) ? [] : .escapeSlashes
            if contains(.indentationTwoSpaces) { result.insert(.indentationTwoSpaces) }
            else if contains(.prettyPrinted) { result.insert(.prettyPrinted) }
            if contains(.sortedKeys) { result.insert(.sortedKeys) }
            if contains(.escapeUnicode) { result.insert(.escapeUnicode) }
            if contains(.newlineAtEnd) { result.insert(.newlineAtEnd) }
            if contains(.infAndNaNAsNull) { result.insert(.infAndNaNAsNull) }
            else if contains(.allowInfAndNaN) { result.insert(.allowInfAndNaN) }
            return result
        }
    }

    static let invalidRoot = JSONError.invalidData("Top-level JSON value must be an array or dictionary")
    static let invalidObject = JSONError.invalidData("Invalid JSON object")
    static let depthLimit = 512

    /// Returns NSDictionary, NSArray, NSString, NSNumber or NSNull.
    public static func jsonObject(with data: Data, options: ReadingOptions = []) throws -> Any {
        let doc = try JSONDocument(data: data, options: options.contains(.json5Allowed) ? .json5 : [])
        return try doc.withRootValue { root in
            guard options.contains(.fragmentsAllowed) || root.node.isArray || root.node.isObject else {
                throw invalidRoot
            }
            return try options.materialize(root.node, depth: 0)
        }
    }

    /// Accepts a Foundation or Swift object graph, or a parsed DOM subtree.
    public static func data(withJSONObject obj: Any, options: WritingOptions = []) throws -> Data {
        let value: JSONValue
        switch obj {
        case let item as JSONValue: value = item
        case let array as JSONArray: value = array.base
        case let object as JSONObject: value = object.base
        default: return try ObjectWriter.run(obj, options: options, validating: false)
        }
        guard options.contains(.fragmentsAllowed) || value.node.isArray || value.node.isObject else {
            throw invalidRoot
        }
        return try value.data(options: options.format)
    }

    /// Checks a Foundation or Swift array or dictionary without producing output.
    public static func isValidJSONObject(_ obj: Any) -> Bool {
        (try? ObjectWriter.run(obj, options: [], validating: true)) != nil
    }
}

private extension ReerJSONSerialization.ReadingOptions {
    func materialize(_ node: JSON, depth: Int) throws -> AnyObject {
        let pointer = node.pointer
        switch node.type {
        case .null: return NSNull()
        case .bool: return NSNumber(value: yyjson_get_bool(pointer))
        case .number:
            if yyjson_is_uint(pointer) { return NSNumber(value: yyjson_get_uint(pointer)) }
            if yyjson_is_sint(pointer) { return NSNumber(value: yyjson_get_sint(pointer)) }
            return NSNumber(value: yyjson_get_real(pointer))
        case .string:
            if contains(.mutableLeaves) { return NSMutableString(string: node.string!) }
            return node.string! as NSString
        case .array, .object:
            guard depth < ReerJSONSerialization.depthLimit else { throw ReerJSONSerialization.invalidObject }
            return try container(node, depth: depth + 1)
        default:
            throw ReerJSONSerialization.invalidObject
        }
    }

    func container(_ node: JSON, depth: Int) throws -> AnyObject {
        if node.isArray {
            if contains(.mutableContainers) {
                let result = NSMutableArray(capacity: node.count)
                try node.elements { result.add(try materialize($0, depth: depth)) }
                return result
            }
            var result = [AnyObject]()
            result.reserveCapacity(node.count)
            try node.elements { result.append(try materialize($0, depth: depth)) }
            return result as NSArray
        }
        if contains(.mutableContainers) {
            let result = NSMutableDictionary(capacity: node.count)
            try node.members { result[$0.string!] = try materialize($1, depth: depth) }
            return result
        }
        var result = Dictionary<String, AnyObject>(minimumCapacity: node.count)
        try node.members { result[$0.string!] = try materialize($1, depth: depth) }
        return result as NSDictionary
    }
}
