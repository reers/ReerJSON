import yyjson

/// A failure in the document, streaming or object serialization APIs.
public struct JSONError: Error, Sendable, Equatable, CustomStringConvertible {
    public enum Kind: Equatable, Sendable {
        case invalidJSON, invalidData, writeError
        case missingKey(String), missingValue
        case typeMismatch(expected: String, actual: String)
    }

    public let kind: Kind
    public let path: String
    public let message: String
    private let parserCode: yyjson_read_code

    public var description: String { path.isEmpty ? message : "\(message) (at \(path))" }

    private init(_ kind: Kind, _ message: String, path: String = "", code: yyjson_read_code = 0) {
        self.kind = kind
        self.path = path
        self.message = message
        parserCode = code
    }

    public static func invalidJSON(_ message: String) -> Self { Self(.invalidJSON, message) }
    public static func writeError(_ message: String) -> Self { Self(.writeError, message) }

    public static func invalidData(_ message: String, path: String = "") -> Self {
        Self(.invalidData, message, path: path)
    }

    public static func missingKey(_ key: String, path: String = "") -> Self {
        Self(.missingKey(key), "Missing key '\(key)'", path: path)
    }

    public static func missingValue(path: String = "") -> Self {
        Self(.missingValue, "Value is null or missing", path: path)
    }

    public static func typeMismatch(expected: String, actual: String, path: String = "") -> Self {
        Self(.typeMismatch(expected: expected, actual: actual), "Expected \(expected), got \(actual)", path: path)
    }

    // Stream boundaries are determined by the parser, never by matching error text.
    static func needsInput(_ code: yyjson_read_code) -> Bool {
        switch code {
        case YYJSON_READ_ERROR_UNEXPECTED_END, YYJSON_READ_ERROR_EMPTY_CONTENT, YYJSON_READ_ERROR_MORE: true
        default: false
        }
    }

    init(_ failure: yyjson_read_err) {
        let reason = failure.msg.map { String(cString: $0) } ?? "Read error \(failure.code)"
        self.init(.invalidJSON, reason, code: failure.code)
    }

    init(_ failure: yyjson_write_err) {
        self.init(.writeError, failure.msg.map { String(cString: $0) } ?? "Write error \(failure.code)")
    }
}
