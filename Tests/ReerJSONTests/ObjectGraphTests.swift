import Foundation
import XCTest
import ReerJSON

final class ObjectGraphTests: XCTestCase {
    private typealias Codec = ReerJSONSerialization

    func testNumericArrayOutputMatchesBoxedValues() throws {
        let samples: [Any] = [
            [Int8.min, 0, 1, Int8.max], [Int16.min, 0, 1, Int16.max],
            [UInt8.min, 1, UInt8.max], [UInt16.min, 1, UInt16.max],
            [Int.min, 0, Int.max], [Int32.min, 0, Int32.max], [Int64.min, 0, Int64.max],
            [UInt.min, UInt.max], [UInt32.min, UInt32.max], [UInt64.min, UInt64.max],
            [Float.leastNonzeroMagnitude, -0.0, 0.35, Float.greatestFiniteMagnitude],
            [Double.leastNonzeroMagnitude, -0.0, 1.0, Double.greatestFiniteMagnitude],
            [[1.0, -1.2], [], [0.0, -0.0]], [Int](), [Double](),
            (0..<300).map { [Double($0) / 7.0, Double($0) / 3.0] }
        ]
        for input in samples {
            let boxed = try XCTUnwrap(input as? NSArray)
            XCTAssertTrue(Codec.isValidJSONObject(input))
            for mode: Codec.WritingOptions in [[], .prettyPrinted, [.indentationTwoSpaces, .newlineAtEnd]] {
                XCTAssertEqual(try Codec.data(withJSONObject: input, options: mode),
                               try Codec.data(withJSONObject: boxed, options: mode))
            }
        }

        let invalid: [Any] = [[Float.nan], [1.0, Double.infinity], [[1.0], [-Double.infinity]]]
        for input in invalid {
            XCTAssertFalse(Codec.isValidJSONObject(input))
            XCTAssertThrowsError(try Codec.data(withJSONObject: input))
            for mode: Codec.WritingOptions in [.infAndNaNAsNull, .allowInfAndNaN] {
                XCTAssertEqual(try Codec.data(withJSONObject: input, options: mode),
                               try Codec.data(withJSONObject: XCTUnwrap(input as? NSArray), options: mode))
            }
        }
    }

    func testInputRepresentationsShareFormatting() throws {
        let fields: [String: Any] = [
            "z": [NSNull(), true, -2, 3.5, "a/🌏\t汉字", "line\n\\\"\u{1F}"],
            "a": ["b": [1, 2], "a": []],
            "é": [String: Int]()
        ]
        let root = try JSONValue(data: JSONSerialization.data(withJSONObject: fields, options: .sortedKeys))
        let list = try XCTUnwrap(root["z"])
        let objects: [Any] = [fields, fields as NSDictionary, root, try XCTUnwrap(root.object)]
        let arrays: [Any] = [fields["z"]!, try XCTUnwrap(fields["z"] as? NSArray), list, try XCTUnwrap(list.array)]
        for spaces in [0, 2, 4] {
            for ascii in [true, false] {
                for escapeSlash in [true, false] {
                    for newline in [true, false] {
                        var formatting: Codec.WritingOptions = [.sortedKeys]
                        var dom: JSONWriteOptions = [.sortedKeys]
                        if spaces == 4 { formatting.insert(.prettyPrinted); dom.insert(.prettyPrinted) }
                        if spaces == 2 {
                            formatting.formUnion([.prettyPrinted, .indentationTwoSpaces])
                            dom.insert(.indentationTwoSpaces)
                        }
                        if ascii { formatting.insert(.escapeUnicode); dom.insert(.escapeUnicode) }
                        if escapeSlash { dom.insert(.escapeSlashes) }
                        else { formatting.insert(.withoutEscapingSlashes) }
                        if newline { formatting.insert(.newlineAtEnd); dom.insert(.newlineAtEnd) }
                        for (inputs, tree) in [(objects, root), (arrays, list)] {
                            let expected = try tree.data(options: dom)
                            for input in inputs {
                                let bytes = try Codec.data(withJSONObject: input, options: formatting)
                                XCTAssertEqual(String(decoding: bytes, as: UTF8.self), String(decoding: expected, as: UTF8.self))
                                XCTAssertEqual(bytes.last == 10, newline)
                                XCTAssertEqual(bytes.allSatisfy { $0 < 128 }, ascii)
                            }
                        }
                    }
                }
            }
        }
    }

    func testNumbersMaintainTypeRangeAndSign() throws {
        let source = "[0,1,true,false,-9223372036854775808,9007199254740993,18446744073709551615,-0.0,0.5]"
        let data = Data(source.utf8)
        let values = try XCTUnwrap(Codec.jsonObject(with: data) as? [NSNumber])
        XCTAssertEqual(values[4].int64Value, .min)
        XCTAssertEqual(values[5].int64Value, 9007199254740993)
        XCTAssertEqual(values[6].uint64Value, .max)
        XCTAssertEqual(values[7].doubleValue.sign, .minus)
        XCTAssertEqual(try Codec.data(withJSONObject: values), data)
        let native: [Any] = [Int8.min, Int16.min, Int32.min, Int64.min, UInt8.max, UInt16.max, UInt32.max, UInt64.max]
        let exact = "[-128,-32768,-2147483648,-9223372036854775808,255,65535,4294967295,18446744073709551615]"
        XCTAssertEqual(try Codec.data(withJSONObject: native), Data(exact.utf8))
        let decimal = "0.12345678901234567890123456789"
        let n = NSDecimalNumber(string: decimal)
        XCTAssertEqual(try Codec.data(withJSONObject: [n]), Data("[\(decimal)]".utf8))
    }

    func testScalarPolicyAppliesToSwiftFoundationAndDOM() throws {
        for literal in [#""path\/to""#, "true", "null", "-1", "1.25"] {
            let data = Data(literal.utf8)
            let value = try JSONValue(data: data)
            XCTAssertThrowsError(try Codec.jsonObject(with: data))
            let scalar = try Codec.jsonObject(with: data, options: .fragmentsAllowed)
            for item in [value as Any, scalar] {
                XCTAssertFalse(Codec.isValidJSONObject(item))
                XCTAssertThrowsError(try Codec.data(withJSONObject: item))
                XCTAssertEqual(try Codec.data(withJSONObject: item, options: .fragmentsAllowed), data)
            }
        }
        XCTAssertThrowsError(try Codec.jsonObject(with: Data()))
        XCTAssertThrowsError(try Codec.jsonObject(with: Data("[]{}".utf8)))
    }

    func testMutableGraphAndJSON5() throws {
        let source = Data("{items: ['before',], /*comment*/}".utf8)
        XCTAssertThrowsError(try Codec.jsonObject(with: source))
        let graph = try Codec.jsonObject(with: source, options: [.json5Allowed, .mutableContainers, .mutableLeaves])
        let dict = try XCTUnwrap(graph as? NSMutableDictionary)
        dict["count"] = 2
        #if canImport(Darwin)
        let items = try XCTUnwrap(dict["items"] as? NSMutableArray)
        let text = try XCTUnwrap(items[0] as? NSMutableString)
        text.append("!")
        items.add("after")
        let bytes = try Codec.data(withJSONObject: graph, options: .sortedKeys)
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), #"{"count":2,"items":["before!","after"]}"#)
        #endif
    }

    func testNonFinitePolicy() throws {
        let values = [Double.nan, .infinity, -.infinity]
        let dom = try JSONValue(string: "[NaN,Infinity,-Infinity]", options: .allowInfAndNaN)
        for graph in [values as Any, values as NSArray, dom] {
            XCTAssertFalse(Codec.isValidJSONObject(graph))
            XCTAssertThrowsError(try Codec.data(withJSONObject: graph))
            let bytes = try Codec.data(withJSONObject: graph, options: [.allowInfAndNaN])
            XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "[NaN,Infinity,-Infinity]")
            for mode: Codec.WritingOptions in [.infAndNaNAsNull, [.infAndNaNAsNull, .allowInfAndNaN]] {
                XCTAssertEqual(try Codec.data(withJSONObject: graph, options: mode), Data("[null,null,null]".utf8))
            }
        }
    }

    func testValidationAndWritingAgree() throws {
        let valid: [Any] = [[Any](), [String: Any](), [true, false], ["x": ["y": 1.0]], [NSNull(), "x"] as NSArray]
        let invalid: [Any] = [NSObject(), [1: 2], ["x": [URL(fileURLWithPath: "/")]], ["k": Float.nan],
                              ["x": [[1: 2]]], [NSDecimalNumber.notANumber], [Data()] as NSArray]
        for graph in valid {
            XCTAssertTrue(Codec.isValidJSONObject(graph))
            XCTAssertNoThrow(try Codec.data(withJSONObject: graph))
        }
        for graph in invalid {
            XCTAssertFalse(Codec.isValidJSONObject(graph))
            XCTAssertThrowsError(try Codec.data(withJSONObject: graph))
        }
    }

    func testRepeatedKeysAndControlCharacters() throws {
        let source = Data(#"{"a":1,"a\u0000":2,"a":3,"v":"x\u0000z"}"#.utf8)
        for mode: Codec.ReadingOptions in [[], .mutableContainers] {
            let graph = try Codec.jsonObject(with: source, options: mode)
            let dict = try XCTUnwrap(graph as? NSDictionary)
            XCTAssertEqual(dict["a"] as? Int, 3)
            XCTAssertEqual(dict["a\0"] as? Int, 2)
            XCTAssertEqual(dict["v"] as? String, "x\0z")
            let bytes = try Codec.data(withJSONObject: graph, options: .sortedKeys)
            XCTAssertEqual(try JSONValue(data: bytes)["v"]?.string, "x\0z")
        }
        let controls = String((0..<32).map { Character(Unicode.Scalar($0)!) })
        let s = String(repeating: controls + "🌏/é\\\"", count: 1000)
        for options: Codec.WritingOptions in [[], .escapeUnicode, .withoutEscapingSlashes] {
            let bytes = try Codec.data(withJSONObject: [s], options: options)
            XCTAssertEqual(try JSONDecoder().decode([String].self, from: bytes), [s])
        }
    }

    func testReadWriteFixtures() throws {
        for fixture in ["apache_builds", "twitter", "random", "canada"] {
            let url = try XCTUnwrap(Bundle.module.url(forResource: fixture, withExtension: "json"))
            let bytes = try Data(contentsOf: url)
            let graph = try Codec.jsonObject(with: bytes)
            XCTAssertTrue(Codec.isValidJSONObject(graph))
            let encoded = try Codec.data(withJSONObject: graph, options: .sortedKeys)
            let expected = try JSONValue(data: bytes).data(options: [.sortedKeys, .escapeSlashes])
            XCTAssertTrue(encoded == expected, fixture)
        }
    }

    func testDepthGuard() throws {
        var item: Any = NSNull()
        for _ in 0..<512 { item = [item] }
        XCTAssertTrue(Codec.isValidJSONObject(item))
        let data = try Codec.data(withJSONObject: item)
        XCTAssertNoThrow(try Codec.jsonObject(with: data))
        XCTAssertFalse(Codec.isValidJSONObject([item]))
        XCTAssertThrowsError(try Codec.data(withJSONObject: [item]))
        XCTAssertThrowsError(try Codec.jsonObject(with: Data([91]) + data + Data([93])))
    }
}
