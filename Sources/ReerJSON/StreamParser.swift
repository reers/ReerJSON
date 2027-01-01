//
//  Copyright © 2026 reers.
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in
//  all copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
//  THE SOFTWARE.

import yyjson
import Foundation

// MARK: - JSONStreamMode

/// The parsing mode for a stream of JSON data.
public enum JSONStreamMode: Sendable {
    /// Each top-level JSON value is yielded individually (JSON Lines / NDJSON).
    ///
    /// Values may be separated by any JSON whitespace (space, tab, CR, LF);
    /// strict NDJSON producers should separate values by a single `\n`.
    case jsonLines

    /// The stream is a single JSON array whose elements are yielded one by one.
    case jsonArray
}

// MARK: - JSONStreamParser

/// A streaming JSON parser that extracts individual ``JSONValue`` items from
/// a byte stream, supporting both JSON Lines and JSON Array modes.
///
/// `JSONStreamParser` maintains an internal buffer. You feed data incrementally
/// with ``parse(_:)`` and receive fully-parsed ``JSONValue`` items as they
/// become available. Call ``finalize()`` when the stream ends to flush any
/// remaining buffered data.
///
/// ## JSON Lines Mode
///
/// Each top-level JSON value in the buffer is extracted as a separate item.
/// Values may span multiple ``parse(_:)`` calls.
///
/// ```swift
/// var parser = JSONStreamParser(mode: .jsonLines)
/// let chunk1 = Data("{\"a\":1}\n{\"b\"".utf8)
/// let chunk2 = Data(":2}\n".utf8)
/// let values1 = try parser.parse(chunk1)  // [{"a":1}]
/// let values2 = try parser.parse(chunk2)  // [{"b":2}]
/// ```
///
/// ## JSON Array Mode
///
/// The stream is expected to be a single JSON array (`[...]`).
/// Each array element is yielded individually.
///
/// ```swift
/// var parser = JSONStreamParser(mode: .jsonArray)
/// let items = try parser.parse(Data("[1, 2, 3]".utf8))
/// let remaining = try parser.finalize()
/// // items + remaining contain JSONValues for 1, 2, 3
/// ```
///
/// ## Boundaries between chunks
///
/// JSON tokens that have an explicit terminator (strings, objects, arrays,
/// `true`/`false`/`null`) are always parsed reliably across chunk boundaries.
/// Bare numeric tokens (e.g. `123` or `1.5e10`) are inherently ambiguous when
/// a chunk ends exactly at the end of the number — the next chunk may or may
/// not continue the number. To stay correct, the parser conservatively defers
/// any value whose parse ends exactly at the buffer end; it will be yielded
/// after the next ``parse(_:)`` chunk arrives, or on ``finalize()``.
///
/// In practice, properly-formed NDJSON terminates every value with a newline,
/// so this deferral is invisible to the caller.
public struct JSONStreamParser: Sendable {

    /// The parsing mode.
    public let mode: JSONStreamMode

    /// Options for reading JSON.
    public let options: JSONReadOptions

    private var pending: [UInt8] = []
    private var cursor = Cursor()

    /// Input bytes awaiting emission, including any value deferred at a chunk boundary.
    public var pendingByteCount: Int {
        pending.count + (cursor.deferred == nil ? 0 : cursor.lastItemSize)
    }

    /// Creates a new stream parser.
    public init(mode: JSONStreamMode, options: JSONReadOptions = .default) {
        self.mode = mode
        self.options = options
    }

    /// Feeds data to the parser and returns all complete JSON values found.
    public mutating func parse(_ data: Data) throws -> [JSONValue] {
        try data.withUnsafeBytes { try parse($0) }
    }

    /// Feeds raw bytes to the parser and returns all complete JSON values found.
    public mutating func parse(bytes: UnsafeBufferPointer<UInt8>) throws -> [JSONValue] {
        try parse(UnsafeRawBufferPointer(bytes))
    }

    /// Feeds borrowed bytes to the parser and returns all complete JSON values found.
    public mutating func parse(bytes: Span<UInt8>) throws -> [JSONValue] {
        try bytes.withUnsafeBufferPointer { try parse(bytes: $0) }
    }

    /// Signals end-of-stream and returns any remaining JSON values.
    /// Call `reset()` to reuse the parser.
    public mutating func finalize() throws -> [JSONValue] {
        try drainPending(finalizing: true)
    }

    /// Resets the parser to its initial state, discarding all buffered data.
    public mutating func reset() {
        pending.removeAll(keepingCapacity: pending.capacity <= 64 * 1024)
        cursor = Cursor()
    }

    private mutating func parse(_ input: UnsafeRawBufferPointer) throws -> [JSONValue] {
        guard !input.isEmpty else { return [] }
        if !pending.isEmpty {
            pending.append(contentsOf: input)
            return try drainPending(finalizing: false)
        }
        // Complete records can be read directly from the caller's chunk.
        // Only the unconsumed suffix must outlive this borrow.
        var offset = 0
        defer {
            if offset < input.count { pending.append(contentsOf: input[offset...]) }
        }
        return try cursor.drain(input, offset: &offset, mode: mode, options: options, finalizing: false)
    }

    private mutating func drainPending(finalizing: Bool) throws -> [JSONValue] {
        var offset = 0
        defer {
            if offset == pending.count {
                pending.removeAll(keepingCapacity: pending.capacity <= 64 * 1024)
            } else if offset > 0 {
                pending.removeFirst(offset)
            }
        }
        return try pending.withUnsafeBytes {
            try cursor.drain($0, offset: &offset, mode: mode, options: options, finalizing: finalizing)
        }
    }

    private enum ArrayParseState: Sendable {
        case expectOpenBracket
        case expectElementOrClose
        case expectElementAfterComma
        case expectCommaOrClose
        case done
    }

    private struct Cursor: Sendable {
        var arrayState = ArrayParseState.expectOpenBracket
        var partial = PartialValue()
        var lastItemSize = 128
        var deferred: JSONValue?
        var scannedCommentBytes = 0

        mutating func drain(
            _ bytes: UnsafeRawBufferPointer, offset: inout Int,
            mode: JSONStreamMode, options: JSONReadOptions, finalizing: Bool
        ) throws -> [JSONValue] {
            var items: [JSONValue] = []
            let flags = options.copyingFlags | YYJSON_READ_STOP_WHEN_DONE
            if let deferred {
                items.append(deferred)
                self.deferred = nil
                if mode == .jsonArray { arrayState = .expectCommaOrClose }
            }
            var nextBatch = 0
            while offset < bytes.count {
                let byte = bytes[offset]
                if isJSONWhitespace(byte) {
                    offset += 1
                    continue
                }
                if byte == UInt8(ascii: "/"), options.contains(.allowComments) {
                    guard let end = try commentEnd(in: bytes, at: offset, options: options, finalizing: finalizing) else {
                        break
                    }
                    offset = end
                    continue
                }
                if options.contains(.allowExtendedWhitespace), byte >= 0x80 || byte == 0x0B || byte == 0x0C {
                    let input = UnsafeRawBufferPointer(rebasing: bytes[offset...])
                    guard let length = extendedWhitespaceLength(input) else { break }
                    if length > 0 {
                        offset += length
                        continue
                    }
                }
                if mode == .jsonArray {
                    switch arrayState {
                    case .expectOpenBracket:
                        guard byte == UInt8(ascii: "[") else {
                            throw JSONError.invalidJSON("Expected '[' at start of JSON array stream")
                        }
                        offset += 1
                        arrayState = .expectElementOrClose
                        continue
                    case .expectElementOrClose, .expectElementAfterComma:
                        if byte == UInt8(ascii: "]") {
                            guard arrayState == .expectElementOrClose || options.contains(.allowTrailingCommas) else {
                                throw JSONError.invalidJSON("Trailing comma is not allowed in JSON array stream")
                            }
                            offset += 1
                            arrayState = .done
                            continue
                        }
                    case .expectCommaOrClose:
                        if byte == UInt8(ascii: ",") {
                            arrayState = .expectElementAfterComma
                        } else if byte == UInt8(ascii: "]") {
                            arrayState = .done
                        } else {
                            throw JSONError.invalidJSON("Expected ',' or ']' in JSON array, got '\(Unicode.Scalar(byte))'")
                        }
                        offset += 1
                        continue
                    case .done:
                        throw JSONError.invalidJSON("Unexpected content after JSON array stream")
                    }
                }

                // Batch dense streams only. Cap the data one escaped element
                // keeps alive and try a failed range at most once per chunk.
                let available = bytes.count - offset
                if offset >= nextBatch, available >= 256, partial.isEmpty,
                   lastItemSize <= 256 || available / 4 >= lastItemSize,
                   flags & ~PartialValue.standardFlags == 0 {
                    let limit = offset + min(available, 32 * 1024)
                    let input = UnsafeRawBufferPointer(rebasing: bytes[offset..<limit])
                    if let size = Self.batch(input, mode: mode, flags: flags, into: &items) {
                        offset += size
                        if mode == .jsonArray { arrayState = .expectCommaOrClose }
                        continue
                    }
                    nextBatch = limit
                }

                let input = UnsafeRawBufferPointer(rebasing: bytes[offset...])
                guard let document = try partial.read(input, flags: flags, window: max(96, lastItemSize * 2)) else {
                    break
                }
                let consumed = document.bytesRead
                if consumed == input.count && !finalizing {
                    // A numeric token can continue in the next chunk.
                    // Other values keep their tree until the same boundary
                    // is confirmed, preserving the public emission timing.
                    if hasExplicitEnd(byte) {
                        deferred = JSONValue(document)
                        lastItemSize = consumed
                        offset += consumed
                    }
                    break
                }
                offset += consumed
                lastItemSize = consumed
                items.append(JSONValue(document))
                if mode == .jsonArray { arrayState = .expectCommaOrClose }
            }
            if finalizing {
                if mode == .jsonArray && arrayState != .done {
                    throw JSONError.invalidJSON("Unexpected end of JSON array stream")
                }
                if offset < bytes.count { throw JSONError.invalidJSON("Incomplete JSON value at end of stream") }
            }
            return items
        }

        // yyjson handles comments within a value. At record boundaries we
        // must skip them ourselves, including around array punctuation.
        private mutating func commentEnd(
            in bytes: UnsafeRawBufferPointer, at start: Int, options: JSONReadOptions, finalizing: Bool
        ) throws -> Int? {
            guard start + 1 < bytes.count else { return nil }
            // Keep the last two bytes in the search for a split */ or U+2028/2029.
            var i = start + max(2, scannedCommentBytes - 2)
            scannedCommentBytes = 0
            switch bytes[start + 1] {
            case UInt8(ascii: "*"):
                while i + 1 < bytes.count {
                    if bytes[i] == UInt8(ascii: "*"), bytes[i + 1] == UInt8(ascii: "/") { return i + 2 }
                    i += 1
                }
            case UInt8(ascii: "/"):
                while i < bytes.count {
                    if bytes[i] == 0x0A || bytes[i] == 0x0D { return i + 1 }
                    if bytes[i] == 0xE2, options.contains(.allowExtendedWhitespace), i + 2 < bytes.count,
                       bytes[i + 1] == 0x80, bytes[i + 2] == 0xA8 || bytes[i + 2] == 0xA9 {
                        return i + 3
                    }
                    i += 1
                }
                if finalizing { return bytes.count }
            default:
                throw JSONError.invalidJSON("Invalid comment in JSON stream")
            }
            scannedCommentBytes = bytes.count - start
            return nil
        }

        // In array mode a candidate comma can be nested or quoted. The full
        // parse below must validate the slice before we advance past it.
        private static func arrayEnd(_ bytes: UnsafeRawBufferPointer) -> Int {
            var end = bytes.count - 1
            let objects = bytes[0] == UInt8(ascii: "{")
            while end > 0 {
                let byte = bytes[end]
                if byte == UInt8(ascii: "]") || byte == UInt8(ascii: ",") {
                    if !objects || bytes[end - 1] == UInt8(ascii: "}") { break }
                }
                end -= 1
            }
            return end
        }

        // Replace only top-level newlines. A pre-existing top-level comma
        // must never become valid just because we wrapped the input in [].
        private static func linesEnd(_ bytes: UnsafeMutablePointer<UInt8>, count: Int) -> Int {
            var depth = 0, end = 0, index = 0
            while index < count {
                switch bytes[index] {
                case 0x22:
                    index &+= 1
                    while index < count, bytes[index] != 0x22 {
                        if bytes[index] == 0x5C { index &+= 1 }
                        index &+= 1
                    }
                case 0x7B, 0x5B: depth &+= 1
                case 0x7D, 0x5D: depth &-= 1
                case 0x2C where depth == 0: return end
                case 0x0A where depth == 0:
                    bytes[index] = 0x2C
                    end = index
                default: break
                }
                index &+= 1
            }
            return end
        }

        private static func batch(
            _ input: UnsafeRawBufferPointer, mode: JSONStreamMode, flags: yyjson_read_flag,
            into items: inout [JSONValue]
        ) -> Int? {
            // A large record rarely amortizes a separate scan for newlines.
            if mode == .jsonLines, memchr(input.baseAddress!, 10, min(input.count, 512)) == nil { return nil }
            let size = mode == .jsonArray ? arrayEnd(input) : input.count
            guard size >= 128, let block = NSMutableData(length: size + 2 + Int(YYJSON_PADDING_SIZE)) else { return nil }
            let base = block.mutableBytes
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            bytes[0] = UInt8(ascii: "[")
            base.advanced(by: 1).copyMemory(from: input.baseAddress!, byteCount: size)
            let end = mode == .jsonArray ? size : linesEnd(bytes + 1, count: size)
            guard end >= 128 else { return nil }
            let length = end + 2
            bytes[length - 1] = UInt8(ascii: "]")
            let batchFlags = (flags & ~YYJSON_READ_STOP_WHEN_DONE) | YYJSON_READ_INSITU
            guard let doc = yyjson_read_opts(base.assumingMemoryBound(to: CChar.self), length, batchFlags, nil, nil) else {
                return nil
            }
            let array = JSONValue(JSONDocument(takingOwnershipOf: doc, backing: block)).array!
            let count = items.count + array.count
            if count > items.capacity { items.reserveCapacity(max(count, items.capacity * 2)) }
            for value in array { items.append(value) }
            return end
        }
    }
}

// MARK: - Reading a partial value

/// yyjson's incremental state contains pointers into a fixed, mutable allocation.
/// Grow geometrically, replaying the original bytes only when storage moves.
/// The stream parser uses copy-on-write and JSONIncrementalReader holds its lock.
private final class IncrementalStorage: @unchecked Sendable {
    let capacity: Int
    let storage: NSMutableData
    private let state: OpaquePointer
    private var copied = 0

    init?(count: Int, flags: yyjson_read_flag) {
        capacity = max(4096, count * 2)
        guard let data = NSMutableData(length: capacity + Int(YYJSON_PADDING_SIZE)),
              let state = yyjson_incr_new(
                data.mutableBytes.assumingMemoryBound(to: CChar.self), capacity,
                flags | YYJSON_READ_INSITU | YYJSON_READ_STOP_WHEN_DONE, nil
              ) else { return nil }
        self.storage = data
        self.state = state
    }

    deinit { yyjson_incr_free(state) }

    func read(_ input: UnsafeRawBufferPointer, error: inout yyjson_read_err) -> JSONDocument.Handle? {
        // NSMutableData is zero-filled. The not-yet-written suffix also serves
        // as padding for yyjson when a token is split across two chunks.
        storage.mutableBytes.advanced(by: copied).copyMemory(
            from: input.baseAddress!.advanced(by: copied), byteCount: input.count - copied
        )
        copied = input.count
        return yyjson_incr_read(state, copied, &error)
    }
}

private struct PartialValue: Sendable {
    private var incompleteLength = 0
    private var storage: IncrementalStorage?

    var isEmpty: Bool { incompleteLength == 0 }

    static let standardFlags = YYJSON_READ_STOP_WHEN_DONE | YYJSON_READ_NUMBER_AS_RAW | YYJSON_READ_BIGNUM_AS_RAW

    mutating func read(
        _ input: UnsafeRawBufferPointer, flags: yyjson_read_flag, window: Int
    ) throws -> JSONDocument? {
        let previous = incompleteLength
        incompleteLength = 0
        var failure = yyjson_read_err()
        // Avoid setting up state for short records and one-off splits.
        // A root number must still be readable immediately by feed().
        if previous >= 256, input.count - previous <= previous / 2,
           flags & ~Self.standardFlags == 0, hasExplicitEnd(input[0]) {
            if input.count >= (storage?.capacity ?? 0) || !isKnownUniquelyReferenced(&storage) {
                storage = IncrementalStorage(count: input.count, flags: flags)
            }
            if let current = storage {
                if let doc = current.read(input, error: &failure) {
                    storage = nil
                    let consumed = yyjson_doc_get_read_size(doc)
                    if flags & YYJSON_READ_STOP_WHEN_DONE != 0 || input[consumed...].allSatisfy(isJSONWhitespace) {
                        return JSONDocument(takingOwnershipOf: doc, backing: current.storage)
                    }
                    yyjson_doc_free(doc)
                } else if failure.code == YYJSON_READ_ERROR_MORE {
                    incompleteLength = input.count
                    return nil
                }
                // The incremental reader has stricter limits (e.g. long
                // numbers). Let the ordinary reader decide errors and options.
            }
        }
        storage = nil

        // Non-in-situ reads copy the entire window. Bound it for dense streams
        // and start beyond the known incomplete prefix when resuming an item.
        var length = min(input.count, max(window, previous * 2))
        let start = UnsafeMutableRawPointer(mutating: input.baseAddress!).assumingMemoryBound(to: CChar.self)
        while true {
            if let doc = yyjson_read_opts(start, length, flags, nil, &failure) {
                if length == input.count || yyjson_doc_get_read_size(doc) < length {
                    return JSONDocument(takingOwnershipOf: doc)
                }
                yyjson_doc_free(doc)
            } else if length == input.count {
                guard JSONError.needsInput(failure.code) || Self.isSplitExtension(failure, in: input, flags: flags) else {
                    throw JSONError(failure)
                }
                incompleteLength = length
                return nil
            }
            length = min(input.count, length * 4)
        }
    }

    // yyjson reports some incomplete JSON5 tokens as syntax errors. Only
    // defer an enabled extension when the exact suffix at the error can grow.
    private static func isSplitExtension(
        _ error: yyjson_read_err, in input: UnsafeRawBufferPointer, flags: yyjson_read_flag
    ) -> Bool {
        guard flags & ~standardFlags != 0, (0...input.count).contains(error.pos) else { return false }
        let suffix = UnsafeRawBufferPointer(rebasing: input[error.pos...])
        switch error.code {
        case YYJSON_READ_ERROR_INVALID_COMMENT:
            return flags & YYJSON_READ_ALLOW_COMMENTS != 0 && suffix.isEmpty
        case YYJSON_READ_ERROR_INVALID_NUMBER where flags & YYJSON_READ_ALLOW_EXT_NUMBER != 0:
            if suffix.elementsEqual(".".utf8) { return true }
            let signed = suffix.first == UInt8(ascii: "-") || suffix.first == UInt8(ascii: "+")
            let digits = suffix.dropFirst(signed ? 1 : 0)
            return digits.elementsEqual("0x".utf8) || digits.elementsEqual("0X".utf8)
        case YYJSON_READ_ERROR_INVALID_STRING where flags & YYJSON_READ_ALLOW_EXT_ESCAPE != 0:
            guard suffix.starts(with: "\\x".utf8) else { return false }
            return suffix.count == 2 || (suffix.count == 3 && Unicode.Scalar(suffix[2]).properties.isASCIIHexDigit)
        case YYJSON_READ_ERROR_UNEXPECTED_CONTENT, YYJSON_READ_ERROR_UNEXPECTED_CHARACTER:
            if flags & YYJSON_READ_ALLOW_COMMENTS != 0, suffix.elementsEqual("/".utf8) { return true }
            return flags & YYJSON_READ_ALLOW_EXT_WHITESPACE != 0 && !suffix.isEmpty && extendedWhitespaceLength(suffix) == nil
        default:
            return false
        }
    }
}

// Extra whitespace accepted by yyjson's JSON5 mode. Zero means no match,
// nil means a valid UTF-8 prefix that needs another chunk.
private func extendedWhitespaceLength(_ input: UnsafeRawBufferPointer) -> Int? {
    switch input[0] {
    case 0x0B, 0x0C: return 1
    case 0xC2:
        guard input.count >= 2 else { return nil }
        return input[1] == 0xA0 ? 2 : 0
    case 0xE1, 0xE2, 0xE3, 0xEF:
        guard input.count >= 2 else { return nil }
        let last: UInt8
        switch (input[0], input[1]) {
        case (0xE1, 0x9A), (0xE3, 0x80): last = 0x80
        case (0xE2, 0x81): last = 0x9F
        case (0xEF, 0xBB): last = 0xBF
        case (0xE2, 0x80):
            guard input.count >= 3 else { return nil }
            switch input[2] {
            case 0x80...0x8A, 0xA8, 0xA9, 0xAF: return 3
            default: return 0
            }
        default: return 0
        }
        guard input.count >= 3 else { return nil }
        return input[2] == last ? 3 : 0
    default: return 0
    }
}

private func hasExplicitEnd(_ byte: UInt8) -> Bool {
    byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") || byte == UInt8(ascii: "\"")
}

@inline(__always)
private func isJSONWhitespace(_ byte: UInt8) -> Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
}

// MARK: - JSONIncrementalReader

/// The outcome of feeding a chunk of bytes to a ``JSONIncrementalReader``.
///
/// This is a non-copyable enum because it carries a move-only ``JSONDocument``
/// in the ready state while keeping the "need more data" state explicit.
public enum JSONIncrementalReadResult: ~Copyable {
    /// The reader has fully assembled a complete document.
    case ready(JSONDocument)
    /// The reader needs more input before a document can be produced.
    case needMoreData
}

/// An incremental reader for a single large JSON document.
///
/// Feed chunks of a single large JSON document with ``feed(_:)``.
/// The reader returns a document as soon as the input is complete.
/// Call ``finish()`` to validate any remaining input at end of stream.
///
/// ```swift
/// let reader = try JSONIncrementalReader()
/// for try await chunk in stream {
///     switch try reader.feed(chunk) {
///     case .ready(let doc):
///         // Traverse with doc.withRootValue { ... }
///         return doc
///     case .needMoreData:
///         continue
///     }
/// }
/// ```
///
/// - Note: For a document already fully in memory, prefer
///   ``JSONDocument/init(data:options:)`` which is faster.
///   This type is for when data arrives in chunks over the network.
///
/// - Note: This type is internally synchronized; `feed`, `finish`, and
///   property access are safe to call concurrently from multiple threads.
///
/// Standard JSON containers and strings can resume across chunks. The
/// reader keeps the original bytes for geometric buffer growth and for
/// options such as JSON5 that require the regular yyjson reader.
public final class JSONIncrementalReader: @unchecked Sendable {

    private let lock = LockedState<Void>()
    private var buffer: Data
    private let options: JSONReadOptions
    private var finished: Bool = false
    private var partial = PartialValue()
    private var contentStart = 0

    /// The total number of buffered input bytes.
    public var bufferedByteCount: Int {
        lock.lock(); defer { lock.unlock() }
        return buffer.count
    }

    /// Creates a new incremental reader.
    ///
    /// - Parameters:
    ///   - data: An initial chunk of JSON data (may be empty).
    ///   - options: Options for reading JSON.
    public init(
        data: Data = Data(),
        options: JSONReadOptions = .default
    ) throws {
        buffer = data
        self.options = options
    }

    /// Feeds more data and attempts to parse the accumulated buffer.
    ///
    /// - Parameter data: Additional JSON data (may be empty to retry).
    /// - Returns: ``JSONIncrementalReadResult/ready(_:)`` if the buffer
    ///   contains a complete document, or
    ///   ``JSONIncrementalReadResult/needMoreData`` if more data is required.
    /// - Throws: ``JSONError`` for non-recoverable parse errors, or if the
    ///   reader has already produced a complete document.
    public func feed(_ data: Data) throws -> JSONIncrementalReadResult {
        lock.lock(); defer { lock.unlock() }
        guard !finished else {
            throw JSONError.invalidJSON("Incremental reader already finished")
        }
        if data.isEmpty && !partial.isEmpty { return .needMoreData }
        if buffer.isEmpty {
            buffer = data
        } else {
            buffer.append(data)
        }
        let result: JSONDocument? = try buffer.withUnsafeBytes { bytes in
            let flags = options.copyingFlags
            if flags & ~PartialValue.standardFlags == 0 {
                while contentStart < bytes.count && isJSONWhitespace(bytes[contentStart]) { contentStart += 1 }
            }
            guard contentStart < bytes.count else { return nil }
            let input = UnsafeRawBufferPointer(rebasing: bytes[contentStart...])
            return try partial.read(input, flags: flags, window: input.count)
        }
        guard let document = result else { return .needMoreData }
        finished = true
        buffer = Data()
        return .ready(document)
    }

    /// Signals end-of-stream and returns the completed document.
    ///
    /// - Returns: The parsed ``JSONDocument``.
    /// - Throws: ``JSONError`` if the document is incomplete or malformed.
    public func finish() throws -> JSONDocument {
        lock.lock(); defer { lock.unlock() }
        guard !finished else {
            throw JSONError.invalidJSON("Incremental reader already finished")
        }
        let document = try JSONDocument(data: buffer, options: options)
        partial = PartialValue()
        finished = true
        buffer = Data()
        return document
    }
}
