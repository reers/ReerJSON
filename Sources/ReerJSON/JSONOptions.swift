import yyjson

/// Parsing extensions for documents, values and streams. An empty set selects strict JSON.
public struct JSONReadOptions: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let `default`: Self = []
    /// Accept a single value followed by additional input.
    public static let stopWhenDone = Self(rawValue: YYJSON_READ_STOP_WHEN_DONE)
    /// Retain the original spelling of every number.
    public static let numberAsRaw = Self(rawValue: YYJSON_READ_NUMBER_AS_RAW)
    /// Retain literals that overflow the parser's integer or floating-point range.
    public static let bigNumberAsRaw = Self(rawValue: YYJSON_READ_BIGNUM_AS_RAW)
    public static let allowBOM = Self(rawValue: YYJSON_READ_ALLOW_BOM)
    public static let allowInvalidUnicode = Self(rawValue: YYJSON_READ_ALLOW_INVALID_UNICODE)

    /// Includes comments, trailing commas, unquoted keys and extended literals.
    public static let json5 = Self(rawValue: YYJSON_READ_JSON5)
    public static let allowComments = Self(rawValue: YYJSON_READ_ALLOW_COMMENTS)
    public static let allowTrailingCommas = Self(rawValue: YYJSON_READ_ALLOW_TRAILING_COMMAS)
    public static let allowSingleQuotedStrings = Self(rawValue: YYJSON_READ_ALLOW_SINGLE_QUOTED_STR)
    public static let allowUnquotedKeys = Self(rawValue: YYJSON_READ_ALLOW_UNQUOTED_KEY)
    public static let allowExtendedWhitespace = Self(rawValue: YYJSON_READ_ALLOW_EXT_WHITESPACE)
    public static let allowExtendedEscapes = Self(rawValue: YYJSON_READ_ALLOW_EXT_ESCAPE)
    public static let allowExtendedNumbers = Self(rawValue: YYJSON_READ_ALLOW_EXT_NUMBER)
    public static let allowInfAndNaN = Self(rawValue: YYJSON_READ_ALLOW_INF_AND_NAN)

    // Only the initializer that owns a padded mutable buffer may enable INSITU.
    var copyingFlags: yyjson_read_flag { rawValue & ~YYJSON_READ_INSITU }
}

/// Formatting for JSONValue.data(). The default is compact UTF-8 with unescaped slashes.
public struct JSONWriteOptions: OptionSet, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let `default`: Self = []
    public static let sortedKeys = Self(rawValue: 0x10000)
    public static let newlineAtEnd = Self(rawValue: YYJSON_WRITE_NEWLINE_AT_END)
    /// Four spaces per nesting level.
    public static let prettyPrinted = Self(rawValue: YYJSON_WRITE_PRETTY)
    /// Enables indentation and overrides prettyPrinted.
    public static let indentationTwoSpaces = Self(rawValue: YYJSON_WRITE_PRETTY_TWO_SPACES)
    public static let escapeSlashes = Self(rawValue: YYJSON_WRITE_ESCAPE_SLASHES)
    public static let escapeUnicode = Self(rawValue: YYJSON_WRITE_ESCAPE_UNICODE)
    public static let allowInvalidUnicode = Self(rawValue: YYJSON_WRITE_ALLOW_INVALID_UNICODE)
    public static let allowInfAndNaN = Self(rawValue: YYJSON_WRITE_ALLOW_INF_AND_NAN)
    /// Replace non-finite numbers even when allowInfAndNaN is set.
    public static let infAndNaNAsNull = Self(rawValue: YYJSON_WRITE_INF_AND_NAN_AS_NULL)

    var flags: yyjson_write_flag { rawValue & 0xffff }
}
