import Foundation
import XCTest
@testable import ReerJSON

final class StreamExtensionTests: XCTestCase {
    // Each document ends at the closing delimiter so feed() should return
    // exactly one document, on the last nonempty chunk.
    private let documents: [(String, JSONReadOptions)] = [
        (#"/*intro*/{"k":1}"#, .allowComments),
        ("\u{00A0}[\u{2003}1\u{2028},\u{3000}2\u{0B}]", .allowExtendedWhitespace),
        ("[0x1F,-0X2a,+0x10]", .allowExtendedNumbers),
        ("[0x1F,.2]", [.json5, .numberAsRaw]),
        ("[\u{1680}1\u{2029},\u{202F}2\u{205F},\u{FEFF}3\u{0C}]", .json5),
        ("[.2,-.25,+.75,2.e-1]", .allowExtendedNumbers),
        (#"{"text":"\x61\x4F\x00"}"#, .allowExtendedEscapes),
        (#"{'a':'\x61',b:'\\x65'}"#, .json5),
        (#"/*start*/[0x1F,.2,{'key':'\x61'},]"#, .json5),
    ]

    func testParserMatchesWholeDocumentAtEverySplit() throws {
        for (source, options) in documents {
            let input = Data(source.utf8)
            let root = try JSONValue(data: input, options: options)
            for mode in [JSONStreamMode.jsonLines, .jsonArray] {
                let expected: [Data]
                if mode == .jsonArray {
                    guard let elements = root.array else { continue }
                    expected = try elements.map { try $0.data() }
                } else {
                    expected = [try root.data()]
                }
                for split in 1..<input.count {
                    var parser = JSONStreamParser(mode: mode, options: options)
                    do {
                        var items = try parser.parse(input[..<split])
                        items += try parser.parse(input[split...])
                        items += try parser.finalize()
                        XCTAssertEqual(try items.map { try $0.data() }, expected, "\(source) at \(split)")
                        XCTAssertEqual(parser.pendingByteCount, 0)
                    } catch {
                        XCTFail("\(mode) \(source) at \(split) threw \(error)")
                    }
                }
            }
        }
    }

    func testReaderMatchesWholeDocumentAtEverySplit() throws {
        for (source, options) in documents {
            let input = Data(source.utf8)
            let expected = try JSONValue(data: input, options: options).data()
            for split in 1..<input.count {
                let reader = try JSONIncrementalReader(options: options)
                do {
                    guard case .needMoreData = try reader.feed(input[..<split]) else {
                        return XCTFail("Early completion of \(source) at \(split)")
                    }
                    guard case .ready(let document) = try reader.feed(input[split...]) else {
                        return XCTFail("Missing document for \(source) at \(split)")
                    }
                    let result = try JSONValue(document).data()
                    XCTAssertEqual(result, expected)
                } catch {
                    XCTFail("\(source) at \(split) threw \(error)")
                }
            }
        }
    }

    func testCommentsAroundArrayDelimitersAndAtEOF() throws {
        let source = "/*start*/ [/*a*/1/*b*/,// c\r\n2// d\u{2028}] /*end*/ // done"
        var parser = JSONStreamParser(mode: .jsonArray, options: .json5)
        var items = [JSONValue]()
        for byte in source.utf8 { items += try parser.parse(Data([byte])) }
        items += try parser.finalize()
        XCTAssertEqual(items.map(\.int64), [1, 2])
        XCTAssertEqual(parser.pendingByteCount, 0)

        var lines = JSONStreamParser(mode: .jsonLines, options: .allowComments)
        let values = try lines.parse(Data("1 /*a*/\n// b\n2// tail".utf8)) + lines.finalize()
        XCTAssertEqual(values.map(\.int64), [1, 2])
    }

    func testArrayCommentsRespectDelimitersAndReset() throws {
        var parser = JSONStreamParser(mode: .jsonArray, options: .allowComments)
        for source in ["[1,/**/]", "[1/**/2]", "[1] /**/ 2", "[/!"] {
            XCTAssertThrowsError(try parser.parse(Data(source.utf8)), source)
            parser.reset()
        }
        for source in ["[1]/", "[1]/*/", "[1]/*unfinished"] {
            _ = try parser.parse(Data(source.utf8))
            XCTAssertThrowsError(try parser.finalize(), source)
            parser.reset()
        }
        let values = try parser.parse(Data("[// empty\n]".utf8)) + parser.finalize()
        XCTAssertTrue(values.isEmpty)
    }

    func testTrailingCommentOpenerSplitAfterDocument() throws {
        let reader = try JSONIncrementalReader(options: .allowComments)
        guard case .needMoreData = try reader.feed(Data("{}/".utf8)) else {
            return XCTFail("Expected an incomplete comment")
        }
        guard case .ready(let document) = try reader.feed(Data("*end*/".utf8)) else {
            return XCTFail("Missing document")
        }
        let value = JSONValue(document)
        XCTAssertEqual(value.object?.count, 0)
    }

    func testTruncatedExtensionsFailAtEOF() throws {
        for source in ["/*", "/*abc*", "[0x", "[+0X", "[-.", #"["\x"#, #"["\xF"#] {
            let input = Data(source.utf8)
            var parser = JSONStreamParser(mode: .jsonLines, options: .json5)
            XCTAssertTrue(try parser.parse(input).isEmpty)
            XCTAssertThrowsError(try parser.finalize(), source)
            let reader = try JSONIncrementalReader(options: .json5)
            guard case .needMoreData = try reader.feed(input) else { return XCTFail(source) }
            do {
                _ = try reader.finish()
                XCTFail("Accepted \(source)")
            } catch is JSONError {}
        }
    }

    func testMalformedExtensionsAndDisabledOptionsFailImmediately() throws {
        let invalid = ["/!", "/!/*", "[0xG", "[-0X]", "[.a", "[01.", #"["\xZ"#, #"["\x0z"#, #"["\xG\x"#]
        for (options, sources) in [(JSONReadOptions.json5, invalid), (.default, ["/*", "[0x", "[.", "[\u{2003}", #"["\x"#])] {
            for source in sources {
                let input = Data(source.utf8)
                var parser = JSONStreamParser(mode: .jsonLines, options: options)
                XCTAssertThrowsError(try parser.parse(input), source)
                let reader = try JSONIncrementalReader(options: options)
                do {
                    _ = try reader.feed(input)
                    XCTFail("Deferred \(source)")
                } catch is JSONError {}
            }
        }
    }
}

final class StreamAsyncFailureTests: XCTestCase {
    private enum SourceError: Error { case disconnected }

    @MainActor
    func testUpstreamFailureDoesNotFlushPartialRecord() async throws {
        let input = Data("1\n2\n3".utf8)
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(input)
            continuation.finish(throwing: SourceError.disconnected)
        }
        var decoded = [Int]()
        do {
            for try await item in chunks.decode(Int.self) { decoded.append(item) }
            XCTFail("Expected the upstream failure")
        } catch SourceError.disconnected {}
        XCTAssertEqual(decoded, [1, 2])

        let bytes = AsyncThrowingStream<UInt8, Error> { continuation in
            for byte in input { continuation.yield(byte) }
            continuation.finish(throwing: SourceError.disconnected)
        }
        var values = [Int64]()
        do {
            for try await item in bytes.jsonValues(chunkSize: input.count) {
                values.append(try XCTUnwrap(item.int64))
            }
            XCTFail("Expected the upstream failure")
        } catch SourceError.disconnected {}
        XCTAssertEqual(values, [1, 2])
    }

    @MainActor
    func testEarlyBreakLeavesNextChunkUnread() async throws {
        let chunks = AsyncStream<Data> { continuation in
            continuation.yield(Data("1\n2\n".utf8))
            continuation.yield(Data("3\n".utf8))
            continuation.finish()
        }
        for try await item in chunks.jsonValues() {
            XCTAssertEqual(item.int64, 1)
            break
        }
        var remaining = chunks.makeAsyncIterator()
        let chunk = await remaining.next()
        XCTAssertEqual(chunk, Data("3\n".utf8))
    }

    @MainActor
    func testCancellationDoesNotFinalizeIncompleteArray() async throws {
        let input = Data("[1,".utf8)
        func check<S: AsyncSequence & Sendable>(_ source: S) async throws where S.Element == JSONValue {
            // Cancel only the consumer, leaving XCTest's task unaffected.
            let task = Task.detached {
                var iterator = source.makeAsyncIterator()
                let first = try await iterator.next()
                XCTAssertEqual(first?.int64, 1)
                withUnsafeCurrentTask { $0?.cancel() }
                _ = try await iterator.next()
            }
            do {
                try await task.value
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
        }

        let chunks = AsyncStream<Data> { continuation in
            continuation.yield(input)
            continuation.finish()
        }
        try await check(chunks.jsonValues(mode: .jsonArray))
        for size in [input.count, input.count + 1] {
            let bytes = AsyncStream<UInt8> { continuation in
                for byte in input { continuation.yield(byte) }
                continuation.finish()
            }
            try await check(bytes.jsonValues(mode: .jsonArray, chunkSize: size))
        }
    }

    @MainActor
    func testCancellationDuringReadIsNotCleanEOF() async throws {
        let task = Task.detached {
            let source = AsyncStream<Data>(unfolding: {
                withUnsafeCurrentTask { $0?.cancel() }
                return nil
            })
            var iterator = source.jsonValues().makeAsyncIterator()
            _ = try await iterator.next()
        }
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }
}

final class StreamRobustnessTests: XCTestCase {
    func testQuotedAndNestedDelimitersAcrossBatchLimit() throws {
        for mode in [JSONStreamMode.jsonLines, .jsonArray] {
            let separator = mode == .jsonLines ? "\n" : ","
            let prefix = String(repeating: #"{"v":1}"# + separator, count: 250)
            let tail = #"\"},]🦊","nested":[1,{"v":2}]}"#
            for split in 0...tail.utf8.count {
                let start = prefix + #"{"text":""#
                let padding = String(repeating: "a", count: 32 * 1024 - start.utf8.count - split)
                let content = start + padding + tail + separator + "42"
                let input = mode == .jsonArray ? "[" + content + "]" : content + "\n"
                var parser = JSONStreamParser(mode: mode)
                let items = try parser.parse(Data(input.utf8)) + parser.finalize()
                XCTAssertEqual(items.count, 252)
                XCTAssertEqual(items.dropLast().last?["text"]?.string, padding + "\"},]🦊")
                XCTAssertEqual(items.dropLast().last?["nested"]?[1]?["v"]?.int64, 2)
                XCTAssertEqual(items.last?.int64, 42)
            }
        }
    }

    func testIrregularAndEmptyChunksMatchSingleDocument() throws {
        let records = (0..<1500).map {
            #"{"id":\#($0),"text":"🦊\\\"\uD83D\uDE00","items":[null,false,-1.45e-12]}"#
        }
        let array = "[" + records.joined(separator: ",") + "]"
        let expected = try XCTUnwrap(JSONValue(string: array).array).map { try $0.data() }
        for mode in [JSONStreamMode.jsonLines, .jsonArray] {
            let input = Data((mode == .jsonArray ? array : records.joined(separator: "\r\n")).utf8)
            var parser = JSONStreamParser(mode: mode)
            var items = [JSONValue]()
            var seed: UInt32 = 17
            var start = 0
            while start < input.count {
                seed = seed &* 1664525 &+ 1013904223
                let end = min(input.count, start + 1 + Int(seed % 4096))
                items += try parser.parse(input[start..<end])
                XCTAssertTrue(try parser.parse(Data()).isEmpty)
                start = end
            }
            items += try parser.finalize()
            XCTAssertEqual(try items.map { try $0.data() }, expected)
            XCTAssertEqual(parser.pendingByteCount, 0)
        }
    }

    func testLongRawNumberAndDeepNestingSurviveIncrementalFallback() throws {
        let digits = String(repeating: "1234567890", count: 205)
        let nested = String(repeating: "[", count: 1024) + "0" + String(repeating: "]", count: 1024)
        for (source, options) in [("[0." + digits + "]", JSONReadOptions.numberAsRaw),
                                  ("[" + digits + "]", .bigNumberAsRaw), (nested, .default)] {
            let input = Data(source.utf8)
            let reader = try JSONIncrementalReader(options: options)
            var parser = JSONStreamParser(mode: .jsonLines, options: options)
            for start in stride(from: 0, to: input.count, by: 61) {
                let end = min(input.count, start + 61)
                let chunk = input[start..<end]
                XCTAssertTrue(try parser.parse(chunk).isEmpty)
                switch try reader.feed(chunk) {
                case .ready(let document):
                    XCTAssertEqual(end, input.count)
                    let output = try JSONValue(document).data()
                    XCTAssertEqual(output, input)
                case .needMoreData:
                    XCTAssertLessThan(end, input.count)
                }
            }
            XCTAssertEqual(try parser.finalize().first?.data(), input)
        }
    }

    func testInvalidAndTruncatedUnicodeAndReset() throws {
        let prefix = Data(("\"" + String(repeating: "a", count: 350)).utf8)
        for partial in [Data([0xF0, 0x9F]), Data(#"\uD83D"#.utf8), Data(#"\u0"#.utf8)] {
            var parser = JSONStreamParser(mode: .jsonLines)
            let reader = try JSONIncrementalReader()
            for chunk in [prefix, partial, Data()] {
                XCTAssertTrue(try parser.parse(chunk).isEmpty)
                guard case .needMoreData = try reader.feed(chunk) else { return XCTFail("Early completion") }
            }
            XCTAssertThrowsError(try parser.finalize())
            do {
                _ = try reader.finish()
                XCTFail("Accepted truncated Unicode")
            } catch is JSONError {}

            parser.reset()
            _ = try parser.parse(prefix)
            _ = try parser.parse(partial)
            XCTAssertThrowsError(try parser.parse(Data("z\"\n".utf8)))
            parser.reset()
            XCTAssertEqual(parser.pendingByteCount, 0)
            XCTAssertEqual(try parser.parse(Data("42\n".utf8)).first?.int64, 42)
        }
    }

    func testChildOutlivesBorrowedBuffersAndLaterBatches() throws {
        var parser = JSONStreamParser(mode: .jsonLines)
        var retained = [JSONValue]()
        for index in 0..<32 {
            let row = #"{"child":{"text":"hello \#(index) \u0000🦊"}}"# + "\n"
            var bytes = Array(String(repeating: row, count: 1000).utf8)
            let items = try bytes.withUnsafeBufferPointer { try parser.parse(bytes: $0) }
            XCTAssertEqual(items.count, 1000)
            retained.append(try XCTUnwrap(items.first?["child"]))
            bytes.resetBytes(in: bytes.indices)
        }
        XCTAssertTrue(try parser.finalize().isEmpty)
        parser.reset()
        for (index, child) in retained.enumerated() {
            XCTAssertEqual(child["text"]?.string, "hello \(index) \0🦊")
        }
    }
}
