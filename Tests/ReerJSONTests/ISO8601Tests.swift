import Foundation
import ReerJSON
import Testing

@Suite("ISO 8601")
struct ISO8601Tests {
    @Test func invalidDatePreservesCodingPath() throws {
        struct Event: Decodable {
            let timestamp: Date
        }

        let decoder = ReerJSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = Data(#"{"timestamp":"invalid"}"#.utf8)
        do {
            _ = try decoder.decode(Event.self, from: data)
            Issue.record("Expected a corrupted date")
        } catch DecodingError.dataCorrupted(let context) {
            #expect(context.codingPath.map(\.stringValue) == ["timestamp"])
        }
    }

    #if !canImport(Darwin)
    @Test(arguments: [
        "2024-06-15T10:30:00.123Z",
        "2024-06-15T18:30:00.123456+08:00",
        "2024-06-15T18:30:00+0800",
    ])
    func fallbackDecodesLikeFoundation(_ timestamp: String) throws {
        let data = try JSONEncoder().encode(timestamp)
        let foundation = JSONDecoder()
        foundation.dateDecodingStrategy = .iso8601
        let decoder = ReerJSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let expected = try foundation.decode(Date.self, from: data)
        #expect(try decoder.decode(Date.self, from: data) == expected)
    }

    @Test func sortedKeysDoesNotRoundUpToTheNextSecond() throws {
        let date = Date(timeIntervalSince1970: 1_735_689_599.9999)
        let encoder = ReerJSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let direct = try encoder.encode(date)
        encoder.outputFormatting = .sortedKeys
        #expect(try encoder.encode(date) == direct)
        #expect(String(decoding: direct, as: UTF8.self) == #""2024-12-31T23:59:59Z""#)
    }
    #endif
}
