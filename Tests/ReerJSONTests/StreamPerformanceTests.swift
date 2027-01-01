import Foundation
import ReerJSON
import XCTest

// REERJSON_BENCH=1 swift test -c release --filter StreamPerformanceTests
final class StreamPerformanceTests: XCTestCase {
    private struct Record: Decodable {
        let id: Int
        let name: String
        let value: Double
        let flag: Bool
    }

    func testStreams() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REERJSON_BENCH"] == "1")
        let rows = (0..<10_000).map {
            #"{"id":\#($0),"name":"item_\#($0)","value":\#(Double($0) * 1.5),"flag":true}"#
        }
        for mode in [JSONStreamMode.jsonLines, .jsonArray] {
            let text = mode == .jsonLines
                ? rows.joined(separator: "\n") + "\n"
                : "[" + rows.joined(separator: ",") + "]"
            let data = Data(text.utf8)
            for size in [64, 4096, data.count] {
                let chunks = split(data, size: size)
                try time("\(mode) DOM \(size)", expected: rows.count) {
                    var parser = JSONStreamParser(mode: mode)
                    var count = 0
                    for chunk in chunks { count += try parser.parse(chunk).count }
                    return count + (try parser.finalize().count)
                }
                try time("\(mode) Codable \(size)", expected: rows.count) {
                    var count = 0
                    if mode == .jsonLines {
                        var decoder = StreamingJSONLinesDecoder(Record.self)
                        for chunk in chunks { count += try decoder.parseBuffer(chunk).count }
                        return count + (try decoder.finalize().count)
                    }
                    var decoder = StreamingJSONArrayDecoder(Record.self)
                    for chunk in chunks { count += try decoder.parseBuffer(chunk).count }
                    return count + (try decoder.finalize().count)
                }
            }
        }
        let numbers = split(Data(("[" + (0..<20_000).map(String.init).joined(separator: ",") + "]").utf8), size: 4096)
        try time("numbers DOM 4096", expected: 20_000) {
            var parser = JSONStreamParser(mode: .jsonArray)
            var count = 0
            for chunk in numbers { count += try parser.parse(chunk).count }
            return count + (try parser.finalize().count)
        }
    }

    func testFragmentedDocument() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REERJSON_BENCH"] == "1")
        let data = Data(("[" + String(repeating: #"{"id":1,"name":"abc"},"#, count: 8192) + "null]").utf8)
        for size in [512, 4096, data.count] {
            let chunks = split(data, size: size)
            try time("single value \(size)", expected: 8193) {
                var parser = JSONStreamParser(mode: .jsonLines)
                var count = 0
                for chunk in chunks { count += try parser.parse(chunk).first?.array?.count ?? 0 }
                return count + (try parser.finalize().first?.array?.count ?? 0)
            }
            try time("incremental reader \(size)", expected: 8193) {
                let reader = try JSONIncrementalReader()
                for chunk in chunks {
                    if case .ready(let document) = try reader.feed(chunk) {
                        return try document.withRootValue { $0.withArray { $0.count } ?? 0 }
                    }
                }
                return try reader.finish().withRootValue { $0.withArray { $0.count } ?? 0 }
            }
        }
    }

    private func split(_ data: Data, size: Int) -> [Data] {
        stride(from: 0, to: data.count, by: size).map { data[$0..<min($0 + size, data.count)] }
    }

    private func time(_ name: String, expected: Int, _ body: () throws -> Int) throws {
        let warmup = try body()
        XCTAssertEqual(warmup, expected)
        var times = [UInt64]()
        for _ in 0..<7 {
            let start = DispatchTime.now().uptimeNanoseconds
            let count = try body()
            times.append(DispatchTime.now().uptimeNanoseconds - start)
            XCTAssertEqual(count, expected)
        }
        print("STREAM \(name) \(times.sorted()[3] / 1000) µs")
    }
}

extension StreamPerformanceTests {
    // Measure iteration separately from the producer's I/O and scheduling.
    private struct Chunks: AsyncSequence, Sendable {
        let data: [Data]

        struct Iterator: AsyncIteratorProtocol {
            var chunks: IndexingIterator<[Data]>
            mutating func next() async -> Data? { chunks.next() }
        }

        func makeAsyncIterator() -> Iterator { Iterator(chunks: data.makeIterator()) }
    }

    @MainActor
    func testAsyncChunks() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REERJSON_BENCH"] == "1")
        guard #available(macOS 15, iOS 18, tvOS 18, watchOS 11, visionOS 2, *) else {
            throw XCTSkip("Isolation-aware iteration requires a newer runtime")
        }
        let row = "{\"id\":1,\"name\":\"hello\",\"value\":0.5,\"flag\":true}\n"
        let chunks = Chunks(data: split(Data(String(repeating: row, count: 10_000).utf8), size: 4096))
        @available(macOS 15, iOS 18, tvOS 18, watchOS 11, visionOS 2, *)
        func measure<S: AsyncSequence>(_ name: String, _ stream: S) async throws {
            var times = [UInt64]()
            for _ in 0..<7 {
                var count = 0
                let start = DispatchTime.now().uptimeNanoseconds
                var iterator = stream.makeAsyncIterator()
                while try await iterator.next(isolation: #isolation) != nil { count += 1 }
                times.append(DispatchTime.now().uptimeNanoseconds - start)
                XCTAssertEqual(count, 10_000)
            }
            print("STREAM async \(name) 4096 \(times.sorted()[3] / 1000) µs")
        }
        try await measure("DOM", chunks.jsonValues())
        try await measure("Codable", chunks.decode(Record.self))
    }
}
