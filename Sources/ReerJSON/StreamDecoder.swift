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

import Foundation

private extension JSONReadOptions {
    var codableStreamingOptions: JSONReadOptions {
        union(.numberAsRaw)
    }
}

// MARK: - StreamingJSONLinesDecoder

/// A streaming decoder for JSON Lines (NDJSON) format.
///
/// Each top-level JSON value in the stream is decoded into `T`.
///
/// Internally this decodes values already parsed by the underlying
/// ``JSONStreamParser``, avoiding an intermediate serialization and reparse
/// round-trip.
///
/// ```swift
/// var decoder = StreamingJSONLinesDecoder(Item.self)
/// let items1 = try decoder.parseBuffer(chunk1)
/// let items2 = try decoder.parseBuffer(chunk2)
/// let remaining = try decoder.finalize()
/// ```
public struct StreamingJSONLinesDecoder<T: Decodable & Sendable>: Sendable {

    private var parser: JSONStreamParser
    private let decoderOptions: ReerJSONDecoder.Options
    private let type: T.Type

    /// Creates a new JSON Lines streaming decoder.
    ///
    /// - Parameters:
    ///   - type: The `Decodable` type to decode each value into.
    ///   - options: Options for reading JSON.
    ///   - decoder: An optional ``ReerJSONDecoder`` with custom strategies.
    ///     If `nil`, a default decoder is used.
    public init(
        _ type: T.Type,
        options: JSONReadOptions = .default,
        decoder: ReerJSONDecoder? = nil
    ) {
        self.type = type
        self.parser = JSONStreamParser(mode: .jsonLines, options: options.codableStreamingOptions)
        self.decoderOptions = decoder?.optionsSnapshot() ?? ReerJSONDecoder.Options()
    }

    /// Feeds data to the decoder and returns all decoded values.
    public mutating func parseBuffer(_ data: Data) throws -> [T] {
        try JSONDecoderImpl.decodeStream(type, from: parser.parse(data), options: decoderOptions)
    }

    /// Signals end-of-stream and returns any remaining decoded values.
    public mutating func finalize() throws -> [T] {
        try JSONDecoderImpl.decodeStream(type, from: parser.finalize(), options: decoderOptions)
    }

    /// Resets the decoder to its initial state.
    public mutating func reset() {
        parser.reset()
    }

}

// MARK: - StreamingJSONArrayDecoder

/// A streaming decoder for JSON array format.
///
/// The stream is expected to be a single JSON array. Each element is decoded
/// individually as it becomes available.
///
/// ```swift
/// var decoder = StreamingJSONArrayDecoder(Item.self)
/// let items1 = try decoder.parseBuffer(chunk1)
/// let items2 = try decoder.parseBuffer(chunk2)
/// let remaining = try decoder.finalize()
/// ```
public struct StreamingJSONArrayDecoder<T: Decodable & Sendable>: Sendable {

    private var parser: JSONStreamParser
    private let decoderOptions: ReerJSONDecoder.Options
    private let type: T.Type

    public init(
        _ type: T.Type,
        options: JSONReadOptions = .default,
        decoder: ReerJSONDecoder? = nil
    ) {
        self.type = type
        self.parser = JSONStreamParser(mode: .jsonArray, options: options.codableStreamingOptions)
        self.decoderOptions = decoder?.optionsSnapshot() ?? ReerJSONDecoder.Options()
    }

    public mutating func parseBuffer(_ data: Data) throws -> [T] {
        try JSONDecoderImpl.decodeStream(type, from: parser.parse(data), options: decoderOptions)
    }

    public mutating func finalize() throws -> [T] {
        try JSONDecoderImpl.decodeStream(type, from: parser.finalize(), options: decoderOptions)
    }

    public mutating func reset() {
        parser.reset()
    }

}

// MARK: - AsyncSequence Adapters

struct PendingQueue<Element: Sendable>: Sendable {
    private var elements: [Element] = []
    private var index = 0

    var capacity: Int {
        elements.capacity
    }

    @inline(__always)
    mutating func popFirst() -> Element? {
        guard index < elements.count else { return nil }
        let element = elements[index]
        index += 1
        if index >= elements.count {
            elements.removeAll(keepingCapacity: true)
            index = 0
        }
        return element
    }

    @inline(__always)
    mutating func replace(with newElements: [Element]) {
        elements = newElements
        index = 0
    }
}

struct ByteChunkBuffer: Sendable {
    private var storage: [UInt8]

    var capacity: Int {
        storage.count
    }

    init(capacity: Int) {
        self.storage = Array(repeating: 0, count: max(1, capacity))
    }

    mutating func readChunk(
        nextByte: () async throws -> UInt8?
    ) async rethrows -> (byteCount: Int, reachedEnd: Bool) {
        var count = 0
        while count < storage.count {
            guard let byte = try await nextByte() else {
                return (count, true)
            }
            storage[count] = byte
            count += 1
        }
        return (count, false)
    }

    func withUnsafeBufferPointer<R>(
        byteCount count: Int,
        _ body: (UnsafeBufferPointer<UInt8>) throws -> R
    ) rethrows -> R {
        try storage.withUnsafeBufferPointer { buffer in
            let clampedCount = Swift.min(Swift.max(count, 0), buffer.count)
            return try body(UnsafeBufferPointer(
                start: buffer.baseAddress,
                count: clampedCount
            ))
        }
    }
}

// The input iterator pulls and parses a whole chunk off the caller's actor.
// The public iterator can then serve queued values on the caller's executor
// without scheduling a round trip for every record.
private struct DataStreamIterator<Upstream: AsyncIteratorProtocol, Item: Sendable>: AsyncIteratorProtocol
where Upstream.Element == Data {
    var source: Upstream
    var parser: JSONStreamParser
    let transform: ([JSONValue]) throws -> [Item]
    var pending = PendingQueue<Item>()
    var exhausted = false

    mutating func next() async throws -> Item? {
        while true {
            if let item = pending.popFirst() { return item }
            if exhausted { return nil }
            try Task.checkCancellation()
            let values: [JSONValue]
            if let chunk = try await source.next() {
                values = try parser.parse(chunk)
            } else {
                // AsyncStream may return nil when a suspended read is cancelled.
                try Task.checkCancellation()
                exhausted = true
                values = try parser.finalize()
            }
            if !values.isEmpty { pending.replace(with: try transform(values)) }
        }
    }
}

private struct ByteStreamIterator<Upstream: AsyncIteratorProtocol>: AsyncIteratorProtocol
where Upstream.Element == UInt8 {
    var source: Upstream
    var parser: JSONStreamParser
    var chunkBuffer: ByteChunkBuffer
    var pending = PendingQueue<JSONValue>()
    var exhausted = false
    var finalized = false

    mutating func next() async throws -> JSONValue? {
        while true {
            if let item = pending.popFirst() { return item }
            if finalized { return nil }
            try Task.checkCancellation()
            if exhausted {
                // A short last read can contain both complete records and
                // a deferred token. Flush it after the earlier records.
                finalized = true
                pending.replace(with: try parser.finalize())
                continue
            }
            let chunk = try await chunkBuffer.readChunk { try await source.next() }
            exhausted = chunk.reachedEnd
            if exhausted { try Task.checkCancellation() }
            let values = try chunkBuffer.withUnsafeBufferPointer(byteCount: chunk.byteCount) {
                try parser.parse(bytes: $0)
            }
            if !values.isEmpty { pending.replace(with: values) }
        }
    }
}

/// An `AsyncSequence` that yields ``JSONValue`` items from chunks of `Data`.
public struct JSONValueStream<Source: AsyncSequence & Sendable>: AsyncSequence, Sendable
where Source.Element == Data {
    public typealias Element = JSONValue

    let source: Source
    let mode: JSONStreamMode
    let options: JSONReadOptions

    public func makeAsyncIterator() -> Iterator {
        Iterator(source: source.makeAsyncIterator(), mode: mode, options: options)
    }

    public struct Iterator: AsyncIteratorProtocol {
        private var input: DataStreamIterator<Source.AsyncIterator, JSONValue>

        init(source: Source.AsyncIterator, mode: JSONStreamMode, options: JSONReadOptions) {
            input = DataStreamIterator(
                source: source,
                parser: JSONStreamParser(mode: mode, options: options),
                transform: { $0 }
            )
        }

        public mutating func next() async throws -> JSONValue? {
            try await input.next()
        }

        @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
        public mutating func next(isolation actor: isolated (any Actor)?) async throws -> JSONValue? {
            if let item = input.pending.popFirst() { return item }
            return try await input.next(isolation: actor)
        }
    }
}

/// An `AsyncSequence` that yields ``JSONValue`` items from an `AsyncSequence` of bytes.
public struct JSONValueByteStream<Source: AsyncSequence & Sendable>: AsyncSequence, Sendable
where Source.Element == UInt8 {
    public typealias Element = JSONValue

    let source: Source
    let mode: JSONStreamMode
    let options: JSONReadOptions
    let chunkSize: Int

    public func makeAsyncIterator() -> Iterator {
        Iterator(
            source: source.makeAsyncIterator(),
            mode: mode, options: options,
            chunkSize: chunkSize
        )
    }

    public struct Iterator: AsyncIteratorProtocol {
        private var input: ByteStreamIterator<Source.AsyncIterator>

        init(
            source: Source.AsyncIterator,
            mode: JSONStreamMode, options: JSONReadOptions,
            chunkSize: Int
        ) {
            input = ByteStreamIterator(
                source: source,
                parser: JSONStreamParser(mode: mode, options: options),
                chunkBuffer: ByteChunkBuffer(capacity: chunkSize)
            )
        }

        public mutating func next() async throws -> JSONValue? {
            try await input.next()
        }

        @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
        public mutating func next(isolation actor: isolated (any Actor)?) async throws -> JSONValue? {
            if let item = input.pending.popFirst() { return item }
            return try await input.next(isolation: actor)
        }
    }
}

/// An `AsyncSequence` that decodes JSON values directly into `Decodable` types.
///
/// Internally this decodes values already parsed by ``JSONStreamParser``,
/// skipping the serialization and reparse round-trip.
public struct DecodingStream<T: Decodable & Sendable, Source: AsyncSequence & Sendable>:
    AsyncSequence, Sendable
where Source.Element == Data {
    public typealias Element = T

    let source: Source
    let mode: JSONStreamMode
    let options: JSONReadOptions
    let decoderOptions: ReerJSONDecoder.Options
    let type: T.Type

    public func makeAsyncIterator() -> Iterator {
        Iterator(
            source: source.makeAsyncIterator(),
            mode: mode, options: options,
            decoderOptions: decoderOptions, type: type
        )
    }

    public struct Iterator: AsyncIteratorProtocol {
        private var input: DataStreamIterator<Source.AsyncIterator, T>

        init(
            source: Source.AsyncIterator,
            mode: JSONStreamMode, options: JSONReadOptions,
            decoderOptions: ReerJSONDecoder.Options, type: T.Type
        ) {
            input = DataStreamIterator(
                source: source,
                parser: JSONStreamParser(mode: mode, options: options.codableStreamingOptions),
                transform: { try JSONDecoderImpl.decodeStream(type, from: $0, options: decoderOptions) }
            )
        }

        public mutating func next() async throws -> T? {
            try await input.next()
        }

        @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
        public mutating func next(isolation actor: isolated (any Actor)?) async throws -> T? {
            if let item = input.pending.popFirst() { return item }
            return try await input.next(isolation: actor)
        }
    }
}

// MARK: - AsyncSequence Extensions

extension AsyncSequence where Element == Data, Self: Sendable {

    /// Returns an `AsyncSequence` of ``JSONValue`` items parsed from this
    /// data stream.
    ///
    /// - Parameters:
    ///   - mode: The stream format (`.jsonLines` or `.jsonArray`).
    ///   - options: Options for reading JSON.
    public func jsonValues(
        mode: JSONStreamMode = .jsonLines,
        options: JSONReadOptions = .default
    ) -> JSONValueStream<Self> {
        JSONValueStream(source: self, mode: mode, options: options)
    }

    /// Returns an `AsyncSequence` that decodes items from this data stream.
    ///
    /// - Parameters:
    ///   - type: The `Decodable` type to decode each value into.
    ///   - mode: The stream format (`.jsonLines` or `.jsonArray`).
    ///   - options: Options for reading JSON.
    ///   - decoder: An optional ``ReerJSONDecoder``. If `nil`, uses a default decoder.
    public func decode<T: Decodable & Sendable>(
        _ type: T.Type,
        mode: JSONStreamMode = .jsonLines,
        options: JSONReadOptions = .default,
        decoder: ReerJSONDecoder? = nil
    ) -> DecodingStream<T, Self> {
        DecodingStream(
            source: self,
            mode: mode, options: options,
            decoderOptions: decoder?.optionsSnapshot() ?? ReerJSONDecoder.Options(),
            type: type
        )
    }
}

extension AsyncSequence where Element == UInt8, Self: Sendable {

    /// Returns an `AsyncSequence` of ``JSONValue`` items parsed from this
    /// byte stream.
    ///
    /// Bytes are batched internally for efficient parsing.
    ///
    /// - Parameters:
    ///   - mode: The stream format (`.jsonLines` or `.jsonArray`).
    ///   - options: Options for reading JSON.
    ///   - chunkSize: Number of bytes to batch before parsing. Default is 4096.
    public func jsonValues(
        mode: JSONStreamMode = .jsonLines,
        options: JSONReadOptions = .default,
        chunkSize: Int = 4096
    ) -> JSONValueByteStream<Self> {
        JSONValueByteStream(
            source: self, mode: mode,
            options: options, chunkSize: chunkSize
        )
    }
}
