import Foundation
import XCTest
import ReerJSON

final class DocumentTests: XCTestCase {
    func testSortedSubtreeWithSharedPrefixesAndRawNumbers() throws {
        let text = #"{"z":["ignore",{"z":{"m":true,"a":null},"a":[{"abcdefghZ":-0.0,"abcdefghA":1.500,"":true},{"b":0,"a":2}],"m":[],"z":3}],"a":false}"#
        var bytes = Data(text.utf8)
        let root = try JSONValue.parseInPlace(consuming: &bytes, options: .numberAsRaw)
        let subtree = try XCTUnwrap(root["z"]?[1])
        let expected = #"{"a":[{"":true,"abcdefghA":1.500,"abcdefghZ":-0.0},{"a":2,"b":0}],"m":[],"z":{"a":null,"m":true},"z":3}"#
        XCTAssertEqual(try subtree.data(options: .sortedKeys), Data(expected.utf8))
        XCTAssertEqual(try root.data(), Data(text.utf8))
        let sorted = try JSONValue(string: expected, options: .numberAsRaw)
        XCTAssertEqual(try sorted.data(options: .sortedKeys), Data(expected.utf8))
    }

    func testSortDeepObjectsAndEscapedKeys() throws {
        let levels = 2000
        let prefix = String(repeating: #"{"z":0,"a":"#, count: levels)
        let input = prefix + "1" + String(repeating: "}", count: levels)
        let expected = String(repeating: #"{"a":"#, count: levels) + "1" + String(repeating: #","z":0}"#, count: levels)
        XCTAssertEqual(try JSONValue(string: input).data(options: .sortedKeys), Data(expected.utf8))

        let dict = ["a": 1, "a\0": 2, "a\0z": 3, "a\0b": 4, "12345678\0z": 5,
                    "12345678\0a": 6, "12345678": 7, "🌍": 8, "": 9, "漢字": 10]
        let output = try JSONValue(data: JSONEncoder().encode(dict)).data(options: .sortedKeys)
        XCTAssertEqual(try JSONValue(data: output).object?.keys, dict.keys.sorted())
        XCTAssertEqual(try ReerJSONSerialization.data(withJSONObject: dict as NSDictionary, options: .sortedKeys), output)
        let encoder = ReerJSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try encoder.encode(dict), output)
    }

    func testOwnedAndScopedTraversalAgree() throws {
        let source = #"{"":false,"a\u0000b":[null,"x\u0000y",true,18446744073709551615,-9223372036854775808,1.25,{}]}"#
        let root = try JSONValue(string: source)
        let object = try XCTUnwrap(root.object)
        XCTAssertEqual(object.keys, ["", "a\0b"])
        XCTAssertEqual(object.map(\.key), object.keys)
        XCTAssertTrue(object.contains(""))
        XCTAssertFalse(object.contains("a"))
        XCTAssertEqual(root[""]?.bool, false)
        XCTAssertNil(root[0])
        let list = try XCTUnwrap(object["a\0b"]?.array)
        XCTAssertEqual(list.count, 7)
        XCTAssertEqual(list[0]?.isNull, true)
        XCTAssertEqual(list[1]?.string, "x\0y")
        XCTAssertEqual(list[2]?.bool, true)
        XCTAssertEqual(list[3]?.uint64, .max)
        XCTAssertNil(list[3]?.int64)
        XCTAssertEqual(list[3]?.number, Double(UInt64.max))
        XCTAssertEqual(list[4]?.int64, .min)
        XCTAssertNil(list[4]?.uint64)
        XCTAssertEqual(list[5]?.number, 1.25)
        XCTAssertNil(list[5]?.int64)
        XCTAssertEqual(list[6]?.object?.isEmpty, true)
        XCTAssertNil(list[-1])
        XCTAssertNil(list[7])
        XCTAssertNil(list[Int.max])
        XCTAssertNil(root["a\0b"]?[""])
        let document = try JSONDocument(data: Data(source.utf8))
        try document.withRootValue { node in
            XCTAssertNil(node.withArray { $0.count })
            var keys = [String]()
            node.withObject { map in
                XCTAssertEqual(map.count, object.count)
                XCTAssertFalse(map.isEmpty)
                XCTAssertNil(map.withValue(forKey: "a") { $0.isNull })
                map.forEach { key, item in
                    keys.append(key)
                    item.withArray { items in
                        XCTAssertFalse(items.isEmpty)
                        XCTAssertEqual(items.count, list.count)
                        XCTAssertNil(items.withElement(at: -1) { $0.isNull })
                        XCTAssertNil(items.withElement(at: list.count) { $0.isNull })
                        var index = 0
                        items.forEach { entry in
                            let value = list[index]
                            XCTAssertEqual(entry.isNull, value?.isNull)
                            XCTAssertEqual(entry.string, value?.string)
                            XCTAssertEqual(entry.bool, value?.bool)
                            XCTAssertEqual(entry.number, value?.number)
                            XCTAssertEqual(entry.int64, value?.int64)
                            XCTAssertEqual(entry.uint64, value?.uint64)
                            index += 1
                        }
                        XCTAssertEqual(index, list.count)
                    }
                }
            }
            XCTAssertEqual(keys, object.keys)
        }
    }

    func testScalarRepresentations() throws {
        for literal in ["true", "false", "null", "0", "-42", "1.0", "-1.23e-4", "9007199254740993",
                        #""""#, #""A🌍\"\\\n\t\u00e9""#, "{}", "[]"] {
            let bytes = Data(literal.utf8)
            let root = try JSONValue(data: bytes)
            let doc = try JSONDocument(string: literal)
            try doc.withRootValue { node in
                XCTAssertEqual(node.cString.map { String(cString: $0) }, root.string)
                XCTAssertEqual(node.string, root.string)
                XCTAssertEqual(node.isNull, root.isNull)
                XCTAssertEqual(node.bool, root.bool)
                XCTAssertEqual(node.number, root.number)
                XCTAssertEqual(node.withObject { $0.isEmpty }, root.object?.isEmpty)
                XCTAssertEqual(node.withArray { $0.isEmpty }, root.array?.isEmpty)
            }
            withExtendedLifetime(root) {
                XCTAssertEqual(root.cString.map { String(cString: $0) }, root.string)
            }
            XCTAssertEqual(try JSONValue(string: root.description).data(), try root.data())
            var input = bytes
            let parsed = try JSONValue.parseInPlace(consuming: &input)
            XCTAssertTrue(input.isEmpty)
            XCTAssertEqual(try parsed.data(), try root.data())
        }
    }

    func testEscapingChildrenAndIteratorsRetainStorage() throws {
        func makeRoot() throws -> JSONValue {
            var bytes = Data(#"xx{"tag":["a,\":\\",{"id":17}],"tag":[]}"#.utf8).dropFirst(2)
            let alias = bytes
            let result = try JSONValue.parseInPlace(consuming: &bytes)
            XCTAssertTrue(bytes.isEmpty)
            XCTAssertEqual(alias.first, 123)
            return result
        }
        var iter = try makeRoot().object!.makeIterator()
        let first = try XCTUnwrap(iter.next()?.value.array)
        XCTAssertEqual(iter.next()?.value.array?.isEmpty, true)
        XCTAssertNil(iter.next())
        var items = first.makeIterator()
        let text = try XCTUnwrap(items.next())
        XCTAssertEqual(text.string, "a,\":\\")
        XCTAssertEqual(items.next()?["id"]?.int64, 17)
        XCTAssertNil(items.next())
        XCTAssertEqual(try JSONValue(string: first.description).data(), try makeRoot()["tag"]?.data())
        var input = Data(#"{"tag":"\u0061\nb"}"#.utf8)
        let doc = try JSONDocument(parsingInPlace: &input)
        XCTAssertTrue(input.isEmpty)
        try doc.withRootValue { node in
            node.withObject { map in
                map.withValue(forKey: "tag") { XCTAssertEqual($0.string, "a\nb") }
            }
        }
    }

    func testSortingRepeatedAndEmbeddedNulKeysNeverChangesSource() throws {
        let text = #"[{"a\u0000z":0,"a\u0000a":1,"a":2,"a":3}]"#
        let root = try JSONValue(string: text)
        let sorted = try root.data(options: .sortedKeys)
        XCTAssertEqual(String(decoding: sorted, as: UTF8.self), #"[{"a":2,"a":3,"a\u0000a":1,"a\u0000z":0}]"#)
        XCTAssertEqual(try root.data(), Data(text.utf8))
        XCTAssertEqual(root[0]?["a"]?.int64, 2)
        XCTAssertEqual(root[0]?.object?.keys, ["a\0z", "a\0a", "a", "a"])
    }

    func testDeepAndWideTraversal() throws {
        let nested = String(repeating: "[", count: 2000) + "0" + String(repeating: "]", count: 2000)
        let root = try JSONValue(string: nested)
        XCTAssertEqual(root.description, nested)
        XCTAssertEqual(try root.data(options: .sortedKeys), Data(nested.utf8))
        let values = Array(0..<10000)
        let data = try JSONEncoder().encode(values)
        let list = try XCTUnwrap(JSONValue(data: data).array)
        XCTAssertEqual(list.compactMap(\.int64), values.map(Int64.init))
        XCTAssertEqual(list.filter { $0.int64! % 2 == 0 }.count, 5000)
        let doc = try JSONDocument(data: data)
        let last = try doc.withRootValue { node in
            node.withArray { $0.withElement(at: 9999) { $0.int64 ?? -1 } ?? -1 }
        }
        XCTAssertEqual(last, 9999)
    }

    func testParserOptionsAndFailureKinds() throws {
        let options: JSONReadOptions = [.json5, .stopWhenDone, .allowBOM]
        let node = try JSONValue(string: "\u{feff}{a:'ok', b:+0x2, /*...*/} more", options: options)
        XCTAssertEqual(node["a"]?.string, "ok")
        XCTAssertEqual(node["b"]?.int64, 2)
        let raw = try JSONValue(string: "[1.500,123456789012345678901]", options: .numberAsRaw)
        XCTAssertEqual(raw[0]?.number, 1.5)
        XCTAssertEqual(raw[0]?.isNull, false)
        XCTAssertEqual(raw.description, "[1.500, 123456789012345678901]")
        let huge = try JSONValue(string: "123456789012345678901", options: .bigNumberAsRaw)
        XCTAssertEqual(huge.description, "123456789012345678901")
        for invalid in ["", " ", "null xyz", "[1,", "NaN", "{a:1}", #""\uZZZZ""#] {
            var bytes = Data(invalid.utf8)
            XCTAssertThrowsError(try JSONValue(data: bytes)) { error in
                XCTAssertEqual((error as? JSONError)?.kind, .invalidJSON)
            }
            XCTAssertThrowsError(try JSONValue.parseInPlace(consuming: &bytes))
            do {
                _ = try JSONDocument(string: invalid)
                XCTFail(invalid)
            } catch let error as JSONError {
                XCTAssertEqual(error.kind, .invalidJSON)
            }
        }
        let error = JSONError.typeMismatch(expected: "number", actual: "string", path: "items.0")
        XCTAssertEqual(error.description, "Expected number, got string (at items.0)")
        XCTAssertEqual(JSONError.missingKey("k").kind, .missingKey("k"))
        XCTAssertEqual(JSONError.missingValue().kind, .missingValue)
        XCTAssertEqual(JSONError.writeError("x").description, "x")
    }
}
