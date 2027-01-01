import Foundation
import XCTest
import ReerJSON

// Run with REERJSON_BENCH=1 swift test -c release --filter SerializationPerformanceTests
final class SerializationPerformanceTests: XCTestCase {
    func testCodable() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REERJSON_BENCH"] == "1")
        try measureModel(ApacheBuilds.self, "apache_builds")
        try measureModel(Twitter.self, "twitter")
        try measureModel(random.self, "random")
        try measureModel(canada.self, "canada")
    }

    private func measureModel<T: Codable & Equatable>(_ type: T.Type, _ name: String) throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json"))
        let data = try Data(contentsOf: url)
        let decoder = ReerJSONDecoder()
        let encoder = ReerJSONEncoder()
        let model = try decoder.decode(type, from: data)
        let rounds = name == "apache_builds" ? 20 : 5
        try measureGraph(name, "decode", rounds) { try decoder.decode(type, from: data) }
        try measureGraph(name, "encode", rounds) { try encoder.encode(model) }
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try decoder.decode(type, from: encoder.encode(model)), model)
        try measureGraph(name, "encode sorted", rounds) { try encoder.encode(model) }
    }

    func testNumericArrays() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REERJSON_BENCH"] == "1")
        let ints = Array(-10_000..<10_000)
        let doubles = ints.map { Double($0) / 3.1 }
        let points = ints.map { [Double($0) / 3.1, Double($0) / 2.9] }
        let inputs: [(String, Any)] = [
            ("Int", ints), ("Double", doubles), ("Float", doubles.map(Float.init)),
            ("Coordinates", points), ("NSNumber", doubles as NSArray)
        ]
        for (name, values) in inputs {
            try measureGraph(name, "array write", 6) {
                try ReerJSONSerialization.data(withJSONObject: values)
            }
        }
    }

    func testObjectGraphs() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REERJSON_BENCH"] == "1")
        for name in ["apache_builds", "twitter", "random", "canada"] {
            let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json"))
            let input = try Data(contentsOf: url)
            let graph = try JSONSerialization.jsonObject(with: input)
            XCTAssertTrue(ReerJSONSerialization.isValidJSONObject(graph))
            let rounds = max(2, 2_000_000 / input.count)
            try measureGraph(name, "read", rounds) { try ReerJSONSerialization.jsonObject(with: input) }
            try measureGraph(name, "write", rounds) { try ReerJSONSerialization.data(withJSONObject: graph) }
            let tree = try JSONValue(data: input)
            try measureGraph(name, "sort DOM", rounds) { try tree.data(options: .sortedKeys) }
            try measureGraph(name, "sort Foundation graph", rounds) {
                try ReerJSONSerialization.data(withJSONObject: graph, options: .sortedKeys)
            }
            try measureGraph(name, "validate", rounds) { ReerJSONSerialization.isValidJSONObject(graph) }
            try measureGraph(name, "Foundation read", rounds) { try JSONSerialization.jsonObject(with: input) }
            try measureGraph(name, "Foundation write", rounds) { try JSONSerialization.data(withJSONObject: graph) }
        }
        let swift: [String: Any] = ["values": (0..<1000).map { ["index": $0, "text": "row \($0)", "valid": true] as [String: Any] }]
        try measureGraph("Swift", "write", 25) { try ReerJSONSerialization.data(withJSONObject: swift) }
        try measureGraph("Swift", "validate", 25) { ReerJSONSerialization.isValidJSONObject(swift) }
        let wide = Dictionary(uniqueKeysWithValues: (-10_000..<10_000).map { ("key_\($0)", $0) })
        try measureGraph("Swift", "sort 20k keys", 2) {
            try ReerJSONSerialization.data(withJSONObject: wide, options: .sortedKeys)
        }
    }

    func testDocumentOperations() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["REERJSON_BENCH"] == "1")
        let url = try XCTUnwrap(Bundle.module.url(forResource: "twitter", withExtension: "json"))
        let input = try Data(contentsOf: url)
        let tree = try JSONValue(data: input)
        print("JSONValue stride", MemoryLayout<JSONValue>.stride)
        try measureGraph("twitter", "parse DOM", 20) { try JSONValue(data: input) }
        try measureGraph("twitter", "walk DOM", 20) { Self.walk(tree) }
        try measureGraph("twitter", "write DOM", 20) { try tree.data() }
    }

    private static func walk(_ node: JSONValue) -> Int {
        if let array = node.array { return array.reduce(0) { $0 + walk($1) } }
        if let object = node.object { return object.reduce(0) { $0 + walk($1.value) } }
        return node.string?.utf8.count ?? 1
    }

    private func measureGraph<T>(_ name: String, _ operation: String, _ rounds: Int, _ body: () throws -> T) throws {
        _ = try body()
        var samples = [Double]()
        for _ in 0..<7 {
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<rounds {
                #if canImport(ObjectiveC)
                try autoreleasepool { _ = try body() }
                #else
                _ = try body()
                #endif
            }
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / Double(rounds) / 1_000)
        }
        print("BENCH \(name) \(operation) \(Int(samples.sorted()[3])) µs")
    }
}
