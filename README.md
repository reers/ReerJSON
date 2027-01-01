# ReerJSON
## A faster version of JSONDecoder & JSONEncoder powered by [yyjson](https://github.com/ibireme/yyjson)

![Coverage: 88%](https://img.shields.io/static/v1?label=coverage&message=88%&color=brightgreen)
[![SwiftPM compatible](https://img.shields.io/badge/SwiftPM-compatible-brightgreen)](https://swift.org/package-manager/)

ReerJSON is a really fast JSON parser, and it's inspired by [ZippyJSON](https://github.com/michaeleisel/ZippyJSON) and [Ananda](https://github.com/nixzhu/Ananda).

> **⚠️Important:** When measuring the performance of Swift libraries, make sure you're building in **Release Mode**. 
> When building Swift code on DEBUG compilation, it can be 10-20x slower than equivalent code on RELEASE.

# Benchmarks

> Tested with `ReerJSON 1.2.2`, `PopJSON 1.5.0`, `swift-yyjson 0.6.1`, `ZippyJSON 1.2.15`, and `IkigaJSON 2.3.2` (300 iterations per test in Release mode).  
> [Code for Benchmarks](https://github.com/vnixx/ReerJSONBenchmark)

## JSONDecoder

### iPhone 16 — iOS 26.5

<img width="2480" height="1400" alt="decoder_iphone16_ios26_5@2x" src="https://github.com/user-attachments/assets/bc49a84f-debd-4799-85ad-d47baf6b17b6" />

### Apple M3 Ultra 96GB — macOS 27.2.1

<img width="2480" height="1400" alt="decoder_m3ultra_macos27_2_1@2x" src="https://github.com/user-attachments/assets/a1c3fe1f-fd39-4f5d-b3e4-f7cf3272e24e" />


## JSONEncoder

### iPhone 16 — iOS 26.5

<img width="2480" height="1400" alt="encoder_iphone16_ios26_5@2x" src="https://github.com/user-attachments/assets/5489b8d5-c6d5-4171-961d-63026f4c78aa" />


### Apple M3 Ultra 96GB — macOS 27.2.1

<img width="2480" height="1400" alt="encoder_m3ultra_macos27_2_1@2x" src="https://github.com/user-attachments/assets/abe07f81-108b-4129-aebe-fed7963a8935" />


# Installation

ReerJSON requires **Swift 6.4 or newer** and supports the following platforms.

| Platform | Requirements |
| --- | --- |
| Apple | macOS 12+, iOS 15+, tvOS 15+, watchOS 9+, Mac Catalyst 15+, visionOS 1+ |
| Linux | [Swift toolchain for Linux](https://www.swift.org/install/linux/) |
| Windows | [Swift toolchain for Windows and Visual Studio C++ build tools](https://www.swift.org/install/windows/) |

## Swift Package Manager

Add ReerJSON to `Package.swift` or your project's Package Dependencies. Windows support starts with 1.2.3.

```swift
.package(url: "https://github.com/reers/ReerJSON.git", from: "1.2.4"),
```

Depend on `ReerJSON` in your target.
```swift
.product(name: "ReerJSON", package: "ReerJSON" ),
```

# Usage

## Decoder && Encoder

`ReerJSONDecoder` and `ReerJSONEncoder` are API-compatible replacements for Foundation's JSONDecoder and JSONEncoder. 
Simply swap the type and add the import, no other code changes required:

```
import ReerJSON

// Before
let decoder = JSONDecoder()
let encoder = JSONEncoder()

// After
let decoder = ReerJSONDecoder()
let encoder = ReerJSONEncoder()
```

All public interfaces, behaviors, error types, and coding strategies are identical to the Foundation counterparts. The ReerJSON test suite includes exhaustive test cases covering every feature, ensuring full compatibility.

## DOM-Style Access

Parse JSON and access values directly without defining types:

```swift
import ReerJSON

let json = #"{"users": [{"name": "Alice"}, {"name": "Bob"}]}"#
let value = try JSONValue(string: json)

// Access nested values with subscripts
if let name = value["users"]?[0]?["name"]?.string {
    print(name) // "Alice"
}
```

A `JSONValue` retains its document, so a child or iterator remains usable after
the root goes out of scope. Use `.int64` or `.uint64` for exact integer tokens.
Out-of-range values return `nil`. The `.number` accessor converts to `Double`
and may round large integers. Use `.string` for strings containing embedded NULs.

For hot DOM traversal, use `JSONDocument` and borrow values from the document
instead of creating escaping `JSONValue` wrappers for every child:

```swift
let document = try JSONDocument(string: json)

let userCount = try document.withRootValue { root in
    root.withObject { object in
        object.withValue(forKey: "users") { users in
            users.withArray { array in
                array.count
            } ?? 0
        } ?? 0
    } ?? 0
}
```

## In-Place Parsing

When you can give up the input buffer, parse it in place:

```swift
var data = try Data(contentsOf: fileURL)
let json = try JSONValue.parseInPlace(consuming: &data)
// On success, data is empty.
```

The parser unescapes strings in writable storage. On Apple platforms, a
uniquely owned buffer with enough space for padding can be reused. Shared
storage or insufficient capacity may cause a copy. On Linux and Windows
the parser uses a private writable copy to keep the string addresses stable.
Discard the input after an error because parsing may already have changed it.

## Streaming

Parse large or incremental JSON inputs without waiting for the complete payload.
Streaming supports both newline-delimited JSON values and a single top-level JSON array.

Use `JSONStreamParser` when you want DOM-style `JSONValue` results:

```swift
import Foundation
import ReerJSON

var parser = JSONStreamParser(mode: .jsonLines)

let firstChunk = Data("{\"id\":1}\n".utf8)
let secondChunk = Data("{\"id\":2}\n".utf8)

let firstValues = try parser.parse(firstChunk)
let secondValues = try parser.parse(secondChunk)
let remainingValues = try parser.finalize()
```

Small records can share a parse tree for a batch of up to 32 KiB of input.
Keeping a `JSONValue` alive also retains its batch. For long-lived results,
you can extract just the Swift values you need.

For a single large document, `JSONIncrementalReader.feed(_:)` returns
`.needMoreData` until it can produce a `.ready` document. Standard JSON
containers and strings can resume across chunks. The reader keeps the original
input to support buffer growth. Extensions such as JSON5 use the regular
reader and can reparse the accumulated bytes on each call.

Use `StreamingJSONLinesDecoder` or `StreamingJSONArrayDecoder` when each item
should be decoded into a `Decodable` type as soon as it is complete:

```swift
import Foundation
import ReerJSON

struct Event: Decodable, Sendable {
    let id: Int
    let name: String
}

var decoder = StreamingJSONLinesDecoder(Event.self)

let events = try decoder.parseBuffer(Data("{\"id\":1,\"name\":\"start\"}\n".utf8))
let remainingEvents = try decoder.finalize()
```

For `AsyncSequence` sources, stream `Data` chunks directly into `JSONValue`
or decoded models. `AsyncSequence<UInt8>` sources can also use `jsonValues`
with an optional `chunkSize`.

```swift
for try await value in dataChunks.jsonValues(mode: .jsonLines) {
    print(value)
}

for try await event in dataChunks.decode(Event.self, mode: .jsonLines) {
    print(event)
}
```

`AsyncSequence` adapters are available on all [supported platforms](#installation).

## JSONSerialization Alternative

Use `ReerJSONSerialization` for Foundation-compatible object graphs. It reads
UTF-8 input and writes Swift and Foundation containers directly to UTF-8.
Call `isValidJSONObject` for a standalone check. Writing already checks values
as it visits them.

```swift
import Foundation
import ReerJSON

let input = Data(#"{"message":"Hello","ids":[1,2]}"#.utf8)
let object = try ReerJSONSerialization.jsonObject(with: input)
let output = try ReerJSONSerialization.data(
    withJSONObject: object,
    options: [.sortedKeys, .indentationTwoSpaces, .newlineAtEnd]
)
```

- Reading returns Foundation containers. Use `.mutableContainers` for editable
  arrays and dictionaries, `.mutableLeaves` for editable strings and
  `.json5Allowed` for JSON5 input.
- Use `.fragmentsAllowed` to read or write a top-level scalar.
  `isValidJSONObject` checks only arrays and dictionaries. Object graphs
  are limited to 512 nested containers. For deeper documents, use `JSONValue`.
- Writing also accepts a `JSONValue`, `JSONObject` or `JSONArray` as the root.
  Slashes are escaped by default. Use `.withoutEscapingSlashes` to keep them
  literal or `.escapeUnicode` for ASCII output.
- Non-finite numbers are rejected by default. `.infAndNaNAsNull` overrides
  `.allowInfAndNaN`. Failures throw `JSONError`.

To benchmark Codable, numeric arrays, object conversion and DOM sorting, run
`REERJSON_BENCH=1 swift test -c release --filter SerializationPerformanceTests`.
The benchmark reports median microseconds per operation across seven batches.

# Differences

The following tables cover the Codable APIs. The object serialization API has its own options and errors, described above.

## Decoder

| Decoder Diff              | Foundation |ReerJSON                   |
|---------------------------|------------|---------------------------|
| JSON5                     | ✅         | ✅                        |                       
| assumesTopLevelDictionary | ✅         | ❌                        |
| `.iso8601` with fractional seconds | Accepted by Swift Foundation 6.2+ | Accepted on Linux and Windows. On Apple platforms, use a custom strategy for fractional seconds. |
| Infinity and NaN          | ±Infinity, ±NaN | ±Infinity, ±NaN, ±Inf and case-insensitive. See [details](https://github.com/reers/ReerJSON/blob/main/Tests/ReerJSONTests/JSONEncoderTests.swift#L1975) |

## Encoder

| Encoder Diff          | Foundation              | ReerJSON                              |
|-----------------------|-------------------------|---------------------------------------|
| Pretty-print colon    | `"key" : value` (space before and after colon) | `"key": value` (space after colon only) |


# License
This project is licensed under the MIT License.
Portions of this project incorporate code from the following source code or test code:

* [swiftlang/swift-foundation](https://github.com/swiftlang/swift-foundation), licensed under the Apache License, Version 2.0.
* [michaeleisel/ZippyJSON](https://github.com/michaeleisel/ZippyJSON), licensed under the MIT License.

See [LICENSE](LICENSE) and [NOTICE.txt](NOTICE.txt) for license details and historical credits.

# Acknowledgments

We would like to express our gratitude to the following projects and their contributors:

* **[ibireme/yyjson](https://github.com/ibireme/yyjson)** - For providing the high-performance JSON parsing library that powers ReerJSON.
* **[swiftlang/swift-foundation](https://github.com/swiftlang/swift-foundation)** - For implementation reference and comprehensive test suites that helped ensure compatibility.
* **[michaeleisel/ZippyJSON](https://github.com/michaeleisel/ZippyJSON)** - For the innovative Swift JSON parsing approach and valuable test cases.
* **[michaeleisel/JJLISO8601DateFormatter](https://github.com/michaeleisel/JJLISO8601DateFormatter)** - For the high-performance date formatting implementation.
* **[nixzhu/Ananda](https://github.com/nixzhu/Ananda)** - For the pioneering work in integrating yyjson with Swift and providing architectural inspiration.

Special thanks to all the open-source contributors who made this project possible.
