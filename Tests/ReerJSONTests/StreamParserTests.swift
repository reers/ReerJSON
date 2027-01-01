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

import XCTest
@testable import ReerJSON

// MARK: - Test Helpers

private struct Item: Codable, Equatable, Sendable {
    let id: Int
    let name: String
}

private struct DecimalItem: Codable, Equatable, Sendable {
    let amount: Decimal
}

private struct SnakeCaseItem: Codable, Equatable, Sendable {
    let fullName: String
}

private final class FailingDataDecodeDecoder: ReerJSONDecoder {
    private(set) var dataDecodeCallCount = 0

    override func decode<T: Decodable>(_ type: T.Type, from data: Data, path: [String] = []) throws -> T {
        dataDecodeCallCount += 1
        throw JSONError.invalidJSON("Streaming decoder should not reparse serialized Data")
    }
}

// MARK: - JSON Lines Tests

final class JSONStreamParserJSONLinesTests: XCTestCase {

    func testSingleCompleteChunk() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        let data = Data("{\"id\":1,\"name\":\"a\"}\n{\"id\":2,\"name\":\"b\"}\n".utf8)
        let values = try parser.parse(data)
        XCTAssertEqual(values.count, 2)
        XCTAssertEqual(values[0]["id"]?.int64, 1)
        XCTAssertEqual(values[1]["name"]?.string, "b")
        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testCrossChunkValues() throws {
        var parser = JSONStreamParser(mode: .jsonLines)

        let chunk1 = Data("{\"id\":1}\n{\"id\"".utf8)
        let values1 = try parser.parse(chunk1)
        XCTAssertEqual(values1.count, 1)
        XCTAssertEqual(values1[0]["id"]?.int64, 1)

        let chunk2 = Data(":2}\n".utf8)
        let values2 = try parser.parse(chunk2)
        XCTAssertEqual(values2.count, 1)
        XCTAssertEqual(values2[0]["id"]?.int64, 2)

        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testEmptyLines() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        let data = Data("\n\n{\"x\":1}\n\n\n{\"x\":2}\n\n".utf8)
        let values = try parser.parse(data)
        XCTAssertEqual(values.count, 2)
        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testWhitespacePadding() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        let data = Data("   {\"a\":1}   \n   {\"a\":2}   ".utf8)
        let values = try parser.parse(data)
        XCTAssertEqual(values.count, 2)
        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testVariousTypes() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        let data = Data("42\n\"hello\"\ntrue\nnull\n[1,2]\n{\"k\":\"v\"}\n".utf8)
        let values = try parser.parse(data)
        XCTAssertEqual(values.count, 6)
        XCTAssertEqual(values[0].int64, 42)
        XCTAssertEqual(values[1].string, "hello")
        XCTAssertEqual(values[2].bool, true)
        XCTAssertTrue(values[3].isNull)
        XCTAssertEqual(values[4].array?.count, 2)
        XCTAssertEqual(values[5]["k"]?.string, "v")
        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testEmptyDataParse() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        let values = try parser.parse(Data())
        XCTAssertTrue(values.isEmpty)
        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testIncompleteJSONAtFinalize() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        _ = try parser.parse(Data("{\"id\":1}".utf8))
        _ = try parser.parse(Data("{\"incomplete".utf8))
        XCTAssertThrowsError(try parser.finalize())
    }

    // MARK: - Boundary / cross-chunk correctness

    /// Regression: yyjson with STOP_WHEN_DONE will happily parse `1` from
    /// a buffer that ends exactly at "1" — but the real input might be
    /// "12345". The parser must defer such tokens until the next chunk or
    /// `finalize()` confirms there is no continuation.
    func testCrossChunkSplitNumber() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        // Send "12345\n" split as "1" / "234" / "5\n".
        let v1 = try parser.parse(Data("1".utf8))
        XCTAssertTrue(v1.isEmpty, "Bare number at end of buffer must not be yielded yet")
        let v2 = try parser.parse(Data("234".utf8))
        XCTAssertTrue(v2.isEmpty)
        let v3 = try parser.parse(Data("5\n".utf8))
        XCTAssertEqual(v3.count, 1)
        XCTAssertEqual(v3[0].int64, 12345)
        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testCrossChunkSplitFloat() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        let v1 = try parser.parse(Data("1.2".utf8))
        XCTAssertTrue(v1.isEmpty)
        let v2 = try parser.parse(Data("3e".utf8))
        XCTAssertTrue(v2.isEmpty)
        let v3 = try parser.parse(Data("4\n".utf8))
        XCTAssertEqual(v3.count, 1)
        XCTAssertEqual(v3[0].number, 1.23e4)
        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    /// Strings end with `"`, so yyjson can detect truncation directly.
    /// Splitting them mid-token must still work.
    func testCrossChunkSplitInsideString() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        let v1 = try parser.parse(Data("\"hel".utf8))
        XCTAssertTrue(v1.isEmpty)
        let v2 = try parser.parse(Data("lo\"\n".utf8))
        XCTAssertEqual(v2.count, 1)
        XCTAssertEqual(v2[0].string, "hello")
    }

    /// A value that ends exactly at the buffer boundary without a trailing
    /// terminator (e.g. {"a":1} with no newline) should still surface on
    /// finalize().
    func testFinalizeFlushesTrailingValueWithoutNewline() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        let v1 = try parser.parse(Data("{\"a\":1}".utf8))
        // May or may not be yielded depending on buffer-end heuristic; the
        // important contract is that finalize() yields it.
        let remaining = try parser.finalize()
        let total = v1 + remaining
        XCTAssertEqual(total.count, 1)
        XCTAssertEqual(total[0]["a"]?.int64, 1)
    }
}

// MARK: - JSON Array Tests

final class JSONStreamParserJSONArrayTests: XCTestCase {

    func testNormalArray() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        let data = Data("[1, 2, 3]".utf8)
        let values = try parser.parse(data)
        XCTAssertEqual(values.count, 3)
        XCTAssertEqual(values[0].int64, 1)
        XCTAssertEqual(values[1].int64, 2)
        XCTAssertEqual(values[2].int64, 3)
        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testNestedObjects() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        let data = Data("[{\"a\":1},{\"b\":[2,3]},{\"c\":{\"d\":4}}]".utf8)
        let values = try parser.parse(data)
        XCTAssertEqual(values.count, 3)
        XCTAssertEqual(values[0]["a"]?.int64, 1)
        XCTAssertEqual(values[1]["b"]?.array?.count, 2)
        XCTAssertEqual(values[2]["c"]?["d"]?.int64, 4)
    }

    func testNestedArrays() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        let data = Data("[[1,2],[3,[4,5]]]".utf8)
        let values = try parser.parse(data)
        XCTAssertEqual(values.count, 2)
        XCTAssertEqual(values[0].array?.count, 2)
    }

    func testEmptyArray() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        let data = Data("[]".utf8)
        let values = try parser.parse(data)
        XCTAssertTrue(values.isEmpty)
        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testTrailingCommaWithOption() throws {
        var parser = JSONStreamParser(mode: .jsonArray, options: .allowTrailingCommas)
        let data = Data("[1, 2, 3,]".utf8)
        let values = try parser.parse(data)
        XCTAssertEqual(values.count, 3)
    }

    func testTrailingCommaWithoutOptionThrows() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        XCTAssertThrowsError(try parser.parse(Data("[1, 2, 3,]".utf8)))
    }

    func testTrailingCommaWithJSON5Option() throws {
        var parser = JSONStreamParser(mode: .jsonArray, options: .json5)
        let values = try parser.parse(Data("[1, 2, 3,]".utf8))
        XCTAssertEqual(values.map(\.int64), [1, 2, 3])
    }

    func testCrossChunkArray() throws {
        var parser = JSONStreamParser(mode: .jsonArray)

        let chunk1 = Data("[{\"id\":1},".utf8)
        let values1 = try parser.parse(chunk1)
        XCTAssertEqual(values1.count, 1)
        XCTAssertEqual(values1[0]["id"]?.int64, 1)

        let chunk2 = Data("{\"id\":2}]".utf8)
        let values2 = try parser.parse(chunk2)
        XCTAssertEqual(values2.count, 1)
        XCTAssertEqual(values2[0]["id"]?.int64, 2)

        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testArrayWithWhitespace() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        let data = Data("  [  1  ,  2  ,  3  ]  ".utf8)
        let values = try parser.parse(data)
        XCTAssertEqual(values.count, 3)
        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testMissingOpenBracket() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        XCTAssertThrowsError(try parser.parse(Data("1, 2, 3]".utf8)))
    }

    func testIncompleteArray() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        _ = try parser.parse(Data("[1, 2".utf8))
        XCTAssertThrowsError(try parser.finalize())
    }

    func testEmptyArrayStreamAtFinalizeThrows() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        XCTAssertThrowsError(try parser.finalize())
    }

    func testTrailingContentAfterArrayThrows() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        XCTAssertThrowsError(try parser.parse(Data("[1] 2".utf8)))
    }

    /// Regression for cross-chunk numeric splitting inside an array.
    /// Without the buffer-end deferral, the parser would commit `1` from
    /// `[1` and then choke on `2` when the second chunk arrives.
    func testCrossChunkArraySplitNumber() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        let v1 = try parser.parse(Data("[1".utf8))
        XCTAssertTrue(v1.isEmpty, "Bare number at buffer end must defer")
        let v2 = try parser.parse(Data("23,456]".utf8))
        XCTAssertEqual(v2.map(\.int64), [123, 456])
        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testCrossChunkArrayTinyChunks() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        let chunks = ["[", "12", "3,", "45", "6", ",", "789", "]"]
        var all: [JSONValue] = []
        for chunk in chunks {
            all += try parser.parse(Data(chunk.utf8))
        }
        all += try parser.finalize()
        XCTAssertEqual(all.map(\.int64), [123, 456, 789])
    }

    func testStringElements() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        let data = Data("[\"hello\", \"world\"]".utf8)
        let values = try parser.parse(data)
        XCTAssertEqual(values.count, 2)
        XCTAssertEqual(values[0].string, "hello")
        XCTAssertEqual(values[1].string, "world")
    }

    func testMixedTypes() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        let data = Data("[1, \"two\", true, null, {\"k\":\"v\"}, [3]]".utf8)
        let values = try parser.parse(data)
        XCTAssertEqual(values.count, 6)
        XCTAssertEqual(values[0].int64, 1)
        XCTAssertEqual(values[1].string, "two")
        XCTAssertEqual(values[2].bool, true)
        XCTAssertTrue(values[3].isNull)
    }
}

// MARK: - Incremental Reader Tests

final class JSONIncrementalReaderTests: XCTestCase {

    func testSingleChunk() throws {
        let reader = try JSONIncrementalReader(data: Data("{\"key\":\"value\"}".utf8))
        let doc = try reader.finish()
        let value = try doc.withRootValue { root in
            root.withObject { object in
                object.withValue(forKey: "key") { value in
                    value.string ?? ""
                } ?? ""
            } ?? ""
        }
        XCTAssertEqual(value, "value")
    }

    func testMultipleChunks() throws {
        let reader = try JSONIncrementalReader(data: Data("{\"ke".utf8))
        // First feed should need more data.
        switch try reader.feed(Data("y\":\"val".utf8)) {
        case .ready(let doc):
            let isNull = try doc.withRootValue { root in root.isNull }
            XCTFail("Should need more data, got doc; root is null: \(isNull)")
        case .needMoreData:
            break
        }
        // Second feed should complete.
        switch try reader.feed(Data("ue\"}".utf8)) {
        case .ready(let doc):
            let value = try doc.withRootValue { root in
                root.withObject { object in
                    object.withValue(forKey: "key") { value in
                        value.string ?? ""
                    } ?? ""
                } ?? ""
            }
            XCTAssertEqual(value, "value")
        case .needMoreData:
            XCTFail("Should have completed parsing")
        }
    }

    func testLargerDocument() throws {
        var items: [[String: Any]] = []
        for i in 0..<100 {
            items.append(["id": i, "name": "item_\(i)"])
        }
        let jsonData = try JSONSerialization.data(withJSONObject: items)

        let chunkSize = 64
        let firstChunk = Data(jsonData[0..<min(chunkSize, jsonData.count)])
        let reader = try JSONIncrementalReader(data: firstChunk)
        var offset = min(chunkSize, jsonData.count)

        var parsed = false
        feedLoop: while offset < jsonData.count {
            let end = min(offset + chunkSize, jsonData.count)
            let chunk = Data(jsonData[offset..<end])
            switch try reader.feed(chunk) {
            case .ready(let doc):
                let count = try doc.withRootValue { root in
                    root.withArray { array in
                        array.count
                    }
                }
                XCTAssertEqual(count, 100)
                parsed = true
                break feedLoop
            case .needMoreData:
                break
            }
            offset = end
        }
        if !parsed {
            let doc = try reader.finish()
            let count = try doc.withRootValue { root in
                root.withArray { array in
                    array.count
                }
            }
            XCTAssertEqual(count, 100)
        }
    }

    func testFinishTwiceThrows() throws {
        let reader = try JSONIncrementalReader(data: Data("42".utf8))
        _ = try reader.finish()
        do {
            _ = try reader.finish()
            XCTFail("Expected error on second finish()")
        } catch {
            // Expected
        }
    }

    func testInvalidJSONIsThrownNotDeferred() throws {
        let reader = try JSONIncrementalReader(data: Data("{\"key\":}".utf8))
        do {
            _ = try reader.finish()
            XCTFail("Expected an error for malformed JSON")
        } catch {
            // Expected
        }
    }

    /// Regression: a JSON error message that happens to contain "Empty
    /// content" or "Unexpected end" used to be misclassified as a
    /// recoverable "need more data" condition. With error-code-based
    /// detection, syntactic errors must surface immediately.
    func testStructuralErrorIsNotMistakenForNeedMore() throws {
        let reader = try JSONIncrementalReader(data: Data())
        // Empty buffer is recoverable.
        do {
            switch try reader.feed(Data()) {
            case .ready:
                XCTFail("Empty buffer should not yield a document")
            case .needMoreData:
                break
            }
        } catch {
            XCTFail("Empty buffer should not throw, got: \(error)")
        }
        // But a structurally invalid chunk must throw.
        let badReader = try JSONIncrementalReader()
        do {
            _ = try badReader.feed(Data("[1,]extra".utf8))
            XCTFail("Structurally invalid JSON should throw")
        } catch {
            // Expected
        }
    }

    /// `JSONIncrementalReader` is documented as `@unchecked Sendable`; this
    /// exercises basic concurrent access to confirm the internal lock works.
    func testConcurrentFeedDoesNotCrash() async throws {
        let reader = try JSONIncrementalReader()
        let chunks: [Data] = [
            Data("{\"a\":".utf8),
            Data("[1,2,".utf8),
            Data("3,4,".utf8),
            Data("5]}".utf8)
        ]
        await withTaskGroup(of: Void.self) { group in
            for chunk in chunks {
                group.addTask {
                    _ = try? reader.feed(chunk)
                }
            }
        }
        // Best-effort: either we've already finished, or finish() completes it.
        do {
            let doc = try reader.finish()
            let hasRoot = try doc.withRootValue { _ in true }
            XCTAssertTrue(hasRoot)
        } catch {
            // Race may have finished it via feed(); that's also acceptable.
        }
    }
}

// MARK: - Edge Cases

final class JSONStreamParserEdgeCaseTests: XCTestCase {

    func testEmptyDataReturnsEmpty() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        let values = try parser.parse(Data())
        XCTAssertTrue(values.isEmpty)
    }

    func testFinalizeEmptyIsOk() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testReset() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        _ = try parser.parse(Data("{\"a\":1}\n".utf8))
        parser.reset()
        XCTAssertEqual(parser.pendingByteCount, 0)
        let values = try parser.parse(Data("{\"b\":2}\n".utf8))
        XCTAssertEqual(values.count, 1)
        XCTAssertEqual(values[0]["b"]?.int64, 2)
    }

    func testPendingByteCount() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        _ = try parser.parse(Data("{\"a\":1}{\"incomplete".utf8))
        XCTAssertTrue(parser.pendingByteCount > 0)
    }

    func testVeryLargeObject() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        var json = "{\"data\":\""
        for _ in 0..<10_000 {
            json += "x"
        }
        json += "\"}\n"
        let values = try parser.parse(Data(json.utf8))
        XCTAssertEqual(values.count, 1)
    }

    func testArrayResetAndReuse() throws {
        var parser = JSONStreamParser(mode: .jsonArray)
        _ = try parser.parse(Data("[1,2]".utf8))
        _ = try parser.finalize()

        parser.reset()
        let values = try parser.parse(Data("[3,4]".utf8))
        XCTAssertEqual(values.count, 2)
        XCTAssertEqual(values[0].int64, 3)
        let remaining = try parser.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }
}

// MARK: - Codable Decoder Tests

final class StreamingDecoderTests: XCTestCase {

    func testJSONLinesDecoder() throws {
        var decoder = StreamingJSONLinesDecoder(Item.self)
        let data = Data("{\"id\":1,\"name\":\"a\"}\n{\"id\":2,\"name\":\"b\"}\n".utf8)
        let items = try decoder.parseBuffer(data)
        XCTAssertEqual(items, [Item(id: 1, name: "a"), Item(id: 2, name: "b")])
        let remaining = try decoder.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testJSONLinesDecoderCrossChunk() throws {
        var decoder = StreamingJSONLinesDecoder(Item.self)
        let items1 = try decoder.parseBuffer(Data("{\"id\":1,\"name\":\"a\"}\n{\"id\"".utf8))
        XCTAssertEqual(items1, [Item(id: 1, name: "a")])
        let items2 = try decoder.parseBuffer(Data(":2,\"name\":\"b\"}\n".utf8))
        XCTAssertEqual(items2, [Item(id: 2, name: "b")])
        let remaining = try decoder.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testJSONArrayDecoder() throws {
        var decoder = StreamingJSONArrayDecoder(Item.self)
        let data = Data("[{\"id\":1,\"name\":\"a\"},{\"id\":2,\"name\":\"b\"}]".utf8)
        let items = try decoder.parseBuffer(data)
        XCTAssertEqual(items, [Item(id: 1, name: "a"), Item(id: 2, name: "b")])
        let remaining = try decoder.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testJSONArrayDecoderCrossChunk() throws {
        var decoder = StreamingJSONArrayDecoder(Item.self)
        let items1 = try decoder.parseBuffer(Data("[{\"id\":1,\"name\":\"a\"},".utf8))
        XCTAssertEqual(items1, [Item(id: 1, name: "a")])
        let items2 = try decoder.parseBuffer(Data("{\"id\":2,\"name\":\"b\"}]".utf8))
        XCTAssertEqual(items2, [Item(id: 2, name: "b")])
        let remaining = try decoder.finalize()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testDecoderReset() throws {
        var decoder = StreamingJSONLinesDecoder(Item.self)
        _ = try decoder.parseBuffer(Data("{\"id\":1,\"name\":\"a\"}\n".utf8))
        decoder.reset()
        let items = try decoder.parseBuffer(Data("{\"id\":2,\"name\":\"b\"}\n".utf8))
        XCTAssertEqual(items, [Item(id: 2, name: "b")])
    }

    func testJSONLinesDecoderDoesNotReparseSerializedData() throws {
        let dataDecoder = FailingDataDecodeDecoder()
        var decoder = StreamingJSONLinesDecoder(Item.self, decoder: dataDecoder)
        let data = Data("{\"id\":1,\"name\":\"a\"}\n".utf8)

        let items = try decoder.parseBuffer(data)

        XCTAssertEqual(items, [Item(id: 1, name: "a")])
        XCTAssertEqual(dataDecoder.dataDecodeCallCount, 0)
    }

    func testJSONLinesDecoderPreservesDecimalWithoutReparsingSerializedData() throws {
        let dataDecoder = FailingDataDecodeDecoder()
        var decoder = StreamingJSONLinesDecoder(DecimalItem.self, decoder: dataDecoder)
        let data = Data("{\"amount\":1234567890.123456789}\n".utf8)

        let items = try decoder.parseBuffer(data)

        XCTAssertEqual(items, [DecimalItem(amount: Decimal(string: "1234567890.123456789")!)])
        XCTAssertEqual(dataDecoder.dataDecodeCallCount, 0)
    }

    func testJSONLinesDecoderUsesDecoderConfigurationSnapshot() throws {
        let baseDecoder = ReerJSONDecoder()
        baseDecoder.keyDecodingStrategy = .convertFromSnakeCase

        var decoder = StreamingJSONLinesDecoder(SnakeCaseItem.self, decoder: baseDecoder)
        baseDecoder.keyDecodingStrategy = .useDefaultKeys

        let items = try decoder.parseBuffer(Data("{\"full_name\":\"Alice\"}\n".utf8))

        XCTAssertEqual(items, [SnakeCaseItem(fullName: "Alice")])
    }
}

// MARK: - AsyncSequence Tests

@available(macOS 10.15, iOS 13.0, tvOS 13.0, watchOS 6.0, *)
final class AsyncStreamTests: XCTestCase {

    func testJSONValueStream() async throws {
        let chunks: [Data] = [
            Data("{\"id\":1}\n{\"id\"".utf8),
            Data(":2}\n{\"id\":3}\n".utf8)
        ]
        let stream = AsyncStream<Data> { continuation in
            for chunk in chunks {
                continuation.yield(chunk)
            }
            continuation.finish()
        }

        var values: [JSONValue] = []
        for try await value in stream.jsonValues(mode: .jsonLines) {
            values.append(value)
        }
        XCTAssertEqual(values.count, 3)
        XCTAssertEqual(values[0]["id"]?.int64, 1)
        XCTAssertEqual(values[1]["id"]?.int64, 2)
        XCTAssertEqual(values[2]["id"]?.int64, 3)
    }

    func testDecodingStream() async throws {
        let chunks: [Data] = [
            Data("{\"id\":1,\"name\":\"a\"}\n".utf8),
            Data("{\"id\":2,\"name\":\"b\"}\n".utf8)
        ]
        let stream = AsyncStream<Data> { continuation in
            for chunk in chunks {
                continuation.yield(chunk)
            }
            continuation.finish()
        }

        var items: [Item] = []
        for try await item in stream.decode(Item.self, mode: .jsonLines) {
            items.append(item)
        }
        XCTAssertEqual(items, [Item(id: 1, name: "a"), Item(id: 2, name: "b")])
    }

    func testJSONArrayValueStream() async throws {
        let chunks: [Data] = [
            Data("[{\"id\":1,\"name\":\"a\"},".utf8),
            Data("{\"id\":2,\"name\":\"b\"}]".utf8)
        ]
        let stream = AsyncStream<Data> { continuation in
            for chunk in chunks {
                continuation.yield(chunk)
            }
            continuation.finish()
        }

        var values: [JSONValue] = []
        for try await value in stream.jsonValues(mode: .jsonArray) {
            values.append(value)
        }
        XCTAssertEqual(values.count, 2)
    }

    func testDecodingStreamArrayMode() async throws {
        let chunks: [Data] = [
            Data("[{\"id\":1,\"name\":\"x\"},".utf8),
            Data("{\"id\":2,\"name\":\"y\"}]".utf8)
        ]
        let stream = AsyncStream<Data> { continuation in
            for chunk in chunks {
                continuation.yield(chunk)
            }
            continuation.finish()
        }

        var items: [Item] = []
        for try await item in stream.decode(Item.self, mode: .jsonArray) {
            items.append(item)
        }
        XCTAssertEqual(items, [Item(id: 1, name: "x"), Item(id: 2, name: "y")])
    }

    func testEmptyStream() async throws {
        let stream = AsyncStream<Data> { continuation in
            continuation.finish()
        }

        var count = 0
        for try await _ in stream.jsonValues(mode: .jsonLines) {
            count += 1
        }
        XCTAssertEqual(count, 0)
    }

    func testDecodingStreamUsesDecoderConfigurationSnapshot() async throws {
        let baseDecoder = ReerJSONDecoder()
        baseDecoder.keyDecodingStrategy = .convertFromSnakeCase
        let chunks = [Data("{\"full_name\":\"Alice\"}\n".utf8)]
        let stream = AsyncStream<Data> { continuation in
            for chunk in chunks {
                continuation.yield(chunk)
            }
            continuation.finish()
        }.decode(SnakeCaseItem.self, mode: .jsonLines, decoder: baseDecoder)

        baseDecoder.keyDecodingStrategy = .useDefaultKeys

        var items: [SnakeCaseItem] = []
        for try await item in stream {
            items.append(item)
        }

        XCTAssertEqual(items, [SnakeCaseItem(fullName: "Alice")])
    }

    func testByteChunkBufferReusesStorageAcrossReads() async throws {
        let bytes = Array("abcdef".utf8)
        var index = 0
        var buffer = ByteChunkBuffer(capacity: 4)

        let first = await buffer.readChunk {
            guard index < bytes.count else { return nil }
            defer { index += 1 }
            return bytes[index]
        }

        let firstData = buffer.withUnsafeBufferPointer(byteCount: first.byteCount) { bytes in
            Data(buffer: bytes)
        }
        XCTAssertEqual(firstData, Data("abcd".utf8))
        XCTAssertFalse(first.reachedEnd)
        XCTAssertEqual(buffer.capacity, 4)

        let second = await buffer.readChunk {
            guard index < bytes.count else { return nil }
            defer { index += 1 }
            return bytes[index]
        }

        let secondData = buffer.withUnsafeBufferPointer(byteCount: second.byteCount) { bytes in
            Data(buffer: bytes)
        }
        XCTAssertEqual(secondData, Data("ef".utf8))
        XCTAssertTrue(second.reachedEnd)
        XCTAssertEqual(buffer.capacity, 4)
    }

    func testByteChunkBufferTreatsNonPositiveCapacityAsOne() async throws {
        let bytes = Array("ab".utf8)
        var index = 0
        var buffer = ByteChunkBuffer(capacity: 0)

        let first = await buffer.readChunk {
            guard index < bytes.count else { return nil }
            defer { index += 1 }
            return bytes[index]
        }

        let firstData = buffer.withUnsafeBufferPointer(byteCount: first.byteCount) { bytes in
            Data(buffer: bytes)
        }
        XCTAssertEqual(firstData, Data("a".utf8))
        XCTAssertFalse(first.reachedEnd)
        XCTAssertEqual(buffer.capacity, 1)
    }

    func testPendingQueueYieldsValuesInOrderAndRetainsStorage() {
        var queue = PendingQueue<Int>()

        XCTAssertNil(queue.popFirst())

        queue.replace(with: [1, 2, 3])
        let capacity = queue.capacity

        XCTAssertGreaterThanOrEqual(capacity, 3)
        XCTAssertEqual(queue.popFirst(), 1)
        XCTAssertEqual(queue.popFirst(), 2)
        XCTAssertEqual(queue.popFirst(), 3)
        XCTAssertNil(queue.popFirst())
        XCTAssertGreaterThanOrEqual(queue.capacity, capacity)

        queue.replace(with: [4])
        XCTAssertEqual(queue.popFirst(), 4)
        XCTAssertNil(queue.popFirst())
    }
}

// MARK: - Chunk boundaries, batched documents and incremental storage

final class StreamBoundaryTests: XCTestCase {
    func testBorrowedChunksAtEverySplit() throws {
        let records = [
            #"{"str":"} , \" \n [ \u0000 🥝", "nested":[1,{"x":true}]}"#,
            String(repeating: " ", count: 3) + "[\n 1,\n 2,\n 3\n]",
            #""a\\b\uD83D\uDE00""#, "null", "false", "1.23e-4",
            #"{"key":"\#(String(repeating: "z", count: 280))"}"#
        ]
        let expected = try records.map { try JSONValue(string: $0).data() }
        for mode in [JSONStreamMode.jsonLines, .jsonArray] {
            let text = mode == .jsonLines ? records.joined(separator: "\r\n") + "\n" :
                "[" + records.joined(separator: ",\n") + "]"
            let bytes = Array(text.utf8)
            for split in 0...bytes.count {
                var parser = JSONStreamParser(mode: mode)
                var items = try bytes.prefix(split).withUnsafeBufferPointer { try parser.parse(bytes: $0) }
                let suffix = bytes.dropFirst(split)
                items += try parser.parse(bytes: suffix.span)
                items += try parser.finalize()
                XCTAssertEqual(try items.map { try $0.data() }, expected, "\(mode) split \(split)")
                XCTAssertEqual(parser.pendingByteCount, 0)
            }
        }
    }

    func testBatchesRetainStringsAndOnlyAcceptValidSeparators() throws {
        let row = #"{"name":"comma, curly } bracket ] \"\u0000结束","id":2}"#
        let rows = Array(repeating: row, count: 2000)
        for mode in [JSONStreamMode.jsonLines, .jsonArray] {
            let array = mode == .jsonArray
            let body = array ? "[" + rows.joined(separator: ",") : rows.joined(separator: "\n")
            var parser = JSONStreamParser(mode: mode)
            let items = try parser.parse(Data((body + (array ? "]" : "\n")).utf8))
            parser.reset()
            XCTAssertEqual(items.count, rows.count)
            XCTAssertTrue(items.allSatisfy { $0["name"]?.string == "comma, curly } bracket ] \"\0结束" })
            for suffix in array ? [",]", ",,0]", "] 2", ",{\"x\":}]"] : [",1\n", "\n[1\n2]\n", "\n\"a\nb\"\n"] {
                parser.reset()
                XCTAssertThrowsError(try parser.parse(Data((body + suffix).utf8)))
            }
        }
    }

    func testPartialParserCopiesResetAndDeferredValues() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        let prefix = #"{"name":""# + String(repeating: "a", count: 400)
        _ = try parser.parse(Data(prefix.utf8))
        _ = try parser.parse(Data("more".utf8))
        var copy = parser
        let first = try parser.parse(Data("A\"}\n".utf8))
        XCTAssertEqual(first.first?["name"]?.string?.suffix(5), "moreA")
        XCTAssertTrue(try copy.parse(Data("B\"}".utf8)).isEmpty)
        XCTAssertEqual(copy.pendingByteCount, prefix.utf8.count + 7)
        XCTAssertTrue(try copy.parse(Data()).isEmpty)
        XCTAssertEqual(try copy.finalize().first?["name"]?.string?.suffix(5), "moreB")
        _ = try parser.parse(Data(prefix.utf8))
        _ = try parser.parse(Data("more".utf8))
        parser.reset()
        XCTAssertEqual(try parser.parse(Data("1\n".utf8)).first?.int64, 1)
        XCTAssertEqual(first.first?["name"]?.string?.suffix(5), "moreA")
    }

    func testIncrementalGrowthAndSplitEscapes() throws {
        let text = #"{"name":"a\\b\u0000\n😀\uD83D\uDE00","number":-123.456e-7,"flags":[true,false,null]}"#
        let data = Data(("[" + Array(repeating: text, count: 230).joined(separator: ",") + "]").utf8)
        for options in [JSONReadOptions.default, .numberAsRaw] {
            let expected = try JSONValue(data: data, options: options).data()
            for size in [1, 17, 513, 4096] {
                let reader = try JSONIncrementalReader(options: options)
                var parser = JSONStreamParser(mode: .jsonLines, options: options)
                for start in stride(from: 0, to: data.count, by: size) {
                    let end = min(start + size, data.count)
                    let chunk = data[start..<end]
                    XCTAssertTrue(try parser.parse(chunk).isEmpty)
                    switch try reader.feed(chunk) {
                    case .ready(let document):
                        XCTAssertEqual(end, data.count)
                        let actual = try JSONValue(document).data()
                        XCTAssertEqual(actual, expected)
                        XCTAssertEqual(reader.bufferedByteCount, 0)
                    case .needMoreData:
                        XCTAssertLessThan(end, data.count)
                        XCTAssertEqual(reader.bufferedByteCount, end)
                    }
                }
                XCTAssertEqual(try parser.finalize().first?.data(), expected)
            }
        }
    }

    func testIncrementalTrailingContentAndExtensions() throws {
        let prefix = #"{"key":""# + String(repeating: "x", count: 600)
        for options in [JSONReadOptions.default, .stopWhenDone] {
            let reader = try JSONIncrementalReader(options: options)
            _ = try reader.feed(Data(prefix.utf8))
            _ = try reader.feed(Data("z".utf8))
            let tail = Data("\"} true".utf8)
            if options.contains(.stopWhenDone) {
                guard case .ready(let document) = try reader.feed(tail) else { return XCTFail("Missing root") }
                let actual = JSONValue(document)
                XCTAssertEqual(actual["key"]?.string?.count, 601)
            } else {
                do {
                    _ = try reader.feed(tail)
                    XCTFail("Accepted content after the root")
                } catch is JSONError {}
            }
        }
        var parser = JSONStreamParser(mode: .jsonArray, options: .json5)
        _ = try parser.parse(Data(("[{text:'" + String(repeating: "a", count: 600)).utf8))
        _ = try parser.parse(Data("b".utf8))
        let values = try parser.parse(Data("',}, 0x10,]".utf8))
        XCTAssertEqual(values.first?["text"]?.string?.count, 601)
        XCTAssertEqual(values.last?.int64, 16)
    }

    func testBatchedDecodingUsesSeparateRootPathsAndRawNumbers() throws {
        let row = #"{"amount":1234567890.123456789}"#
        var decoder = StreamingJSONArrayDecoder(DecimalItem.self)
        let prefix = "[" + String(repeating: row + ",", count: 256)
        let items = try decoder.parseBuffer(Data(prefix.utf8))
        XCTAssertEqual(items, Array(repeating: DecimalItem(amount: Decimal(string: "1234567890.123456789")!), count: 256))
        XCTAssertThrowsError(try decoder.parseBuffer(Data((row + ",{}]").utf8))) { error in
            guard case DecodingError.keyNotFound(let key, let context) = error else {
                return XCTFail("Expected missing key, got \(error)")
            }
            XCTAssertEqual(key.stringValue, "amount")
            XCTAssertTrue(context.codingPath.isEmpty)
        }
    }

    func testReaderSkipsLeadingWhitespaceAndHandlesEmptyRetries() throws {
        let reader = try JSONIncrementalReader(data: Data(" \n".utf8))
        let prefix = String(repeating: "a", count: 500)
        for chunk in [" ", "\"" + prefix, "b", ""] {
            guard case .needMoreData = try reader.feed(Data(chunk.utf8)) else {
                return XCTFail("Unterminated string")
            }
        }
        XCTAssertEqual(reader.bufferedByteCount, 505)
        guard case .ready(let document) = try reader.feed(Data("\" \r\n".utf8)) else {
            return XCTFail("Expected a complete string")
        }
        let value = JSONValue(document)
        XCTAssertEqual(value.string, prefix + "b")
    }

    @MainActor
    func testQueuedAsyncValuesKeepOrderAcrossChunks() async throws {
        let chunks = [Data("1\n2\n3".utf8), Data("\n4\n5\n6".utf8)]
        func source() -> AsyncStream<Data> {
            AsyncStream { continuation in
                for chunk in chunks { continuation.yield(chunk) }
                continuation.finish()
            }
        }
        var values = [Int64]()
        for try await value in source().jsonValues() {
            values.append(try XCTUnwrap(value.int64))
        }
        XCTAssertEqual(values, [1, 2, 3, 4, 5, 6])
        var numbers = [Int]()
        for try await number in source().decode(Int.self) { numbers.append(number) }
        XCTAssertEqual(numbers, [1, 2, 3, 4, 5, 6])
    }

    @MainActor
    func testByteStreamFlushesShortLastRead() async throws {
        func source(_ text: String) -> AsyncStream<UInt8> {
            AsyncStream { continuation in
                for byte in text.utf8 { continuation.yield(byte) }
                continuation.finish()
            }
        }
        for size in [1, 2, 5, 16] {
            var numbers: [Int64] = []
            for try await value in source("1\n2\n345").jsonValues(chunkSize: size) {
                numbers.append(try XCTUnwrap(value.int64))
            }
            XCTAssertEqual(numbers, [1, 2, 345])
        }
        do {
            for try await _ in source("[1,2").jsonValues(mode: .jsonArray, chunkSize: 16) {}
            XCTFail("Missing closing bracket")
        } catch is JSONError {}
    }
}
