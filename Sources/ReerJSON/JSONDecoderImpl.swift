//
// Copyright © 2024 swiftlang.
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
// http://www.apache.org/licenses/LICENSE-2.0
//
//  Copyright © 2025 reers.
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
import yyjson

// MARK: - Internal Fallback Sentinel

enum _DecoderFallbackError: Error {
    case needsRawNumbers
}

// MARK: - Stack-Allocated Decoder State (Zero Heap / Zero ARC Hot Path)

private enum _PathStep {
    case key(any CodingKey)
    case index(Int)
}

private let _inlinePathCapacity = 16
private let _inlineIterCapacity = 16

private struct _DecoderState {
    let optionsPtr: UnsafePointer<ReerJSONDecoder.Options>
    let isDefaultKeys: Bool
    let json5: Bool
    let canReparseRaw: Bool
    let inlinePath: UnsafeMutablePointer<_PathStep>
    var pathDepth: Int = 0
    let overflowPathPtr: UnsafeMutablePointer<[_PathStep]>
    let iterStack: UnsafeMutablePointer<yyjson_obj_iter>
    var iterTop: Int = 0
    let basePathPtr: UnsafePointer<[CodingKey]>?

    @inline(__always)
    init(
        optionsPtr: UnsafePointer<ReerJSONDecoder.Options>,
        canReparseRaw: Bool,
        inlinePath: UnsafeMutablePointer<_PathStep>,
        overflowPathPtr: UnsafeMutablePointer<[_PathStep]>,
        iterStack: UnsafeMutablePointer<yyjson_obj_iter>,
        basePathPtr: UnsafePointer<[CodingKey]>? = nil
    ) {
        self.optionsPtr = optionsPtr
        self.isDefaultKeys = optionsPtr.pointee.keyDecodingStrategy.isDefault
        self.json5 = optionsPtr.pointee.json5
        self.canReparseRaw = canReparseRaw
        self.inlinePath = inlinePath
        self.overflowPathPtr = overflowPathPtr
        self.iterStack = iterStack
        self.basePathPtr = basePathPtr
    }

    @inline(__always)
    var options: ReerJSONDecoder.Options { optionsPtr.pointee }

    @inline(__always)
    var userInfo: [CodingUserInfoKey: Any] {
        if optionsPtr.pointee.userInfo.isEmpty { return [:] }
        return optionsPtr.pointee.userInfo
    }

    @inline(__always)
    mutating func pushKey(_ key: any CodingKey) {
        let d = pathDepth
        if d < _inlinePathCapacity {
            inlinePath.advanced(by: d).initialize(to: .key(key))
        } else {
            overflowPathPtr.pointee.append(.key(key))
        }
        pathDepth = d &+ 1
    }

    @inline(__always)
    mutating func pushIndex(_ index: Int) {
        let d = pathDepth
        if d < _inlinePathCapacity {
            inlinePath.advanced(by: d).initialize(to: .index(index))
        } else {
            overflowPathPtr.pointee.append(.index(index))
        }
        pathDepth = d &+ 1
    }

    @inline(__always)
    mutating func popPath() {
        let d = pathDepth &- 1
        pathDepth = d
        if d < _inlinePathCapacity {
            inlinePath.advanced(by: d).deinitialize(count: 1)
        } else {
            overflowPathPtr.pointee.removeLast()
        }
    }

    mutating func deinitializeAll() {
        let n = min(pathDepth, _inlinePathCapacity)
        if n > 0 {
            inlinePath.deinitialize(count: n)
        }
        pathDepth = 0
        overflowPathPtr.pointee.removeAll(keepingCapacity: false)
    }

    @inline(never)
    func buildCodingPath() -> [CodingKey] {
        var result: [CodingKey] = basePathPtr?.pointee ?? []
        let total = pathDepth
        if total == 0 { return result }
        result.reserveCapacity(result.count + total)
        let inlineCount = min(total, _inlinePathCapacity)
        var i = 0
        while i < inlineCount {
            switch inlinePath[i] {
            case .key(let k): result.append(k)
            case .index(let idx): result.append(_CodingKey(index: idx))
            }
            i &+= 1
        }
        if total > _inlinePathCapacity {
            for step in overflowPathPtr.pointee {
                switch step {
                case .key(let k): result.append(k)
                case .index(let idx): result.append(_CodingKey(index: idx))
                }
            }
        }
        return result
    }

    @inline(never)
    func buildCodingPath(appending key: (some CodingKey)?) -> [CodingKey] {
        var path = buildCodingPath()
        if let key { path.append(key) }
        return path
    }

    @inline(never)
    func buildCodingPath(appendingIndex index: Int) -> [CodingKey] {
        var path = buildCodingPath()
        path.append(_CodingKey(index: index))
        return path
    }

    @inline(__always)
    mutating func allocObjIter(for objPtr: UnsafeMutablePointer<yyjson_val>?) -> UnsafeMutablePointer<yyjson_obj_iter>? {
        let top = iterTop
        guard top < _inlineIterCapacity else { return nil }
        let ptr = iterStack.advanced(by: top)
        guard yyjson_obj_iter_init(objPtr, ptr) else { return nil }
        iterTop = top &+ 1
        return ptr
    }
}

/// Heap-backed `_DecoderState` used exclusively for detached `superDecoder()` instances.
private final class _DetachedDecoderState {
    let optionsPtr: UnsafeMutablePointer<ReerJSONDecoder.Options>
    let overflowPathPtr: UnsafeMutablePointer<[_PathStep]>
    let basePathPtr: UnsafeMutablePointer<[CodingKey]>
    let inlinePath: UnsafeMutablePointer<_PathStep>
    let iterStack: UnsafeMutablePointer<yyjson_obj_iter>
    let statePtr: UnsafeMutablePointer<_DecoderState>

    init(options: ReerJSONDecoder.Options, canReparseRaw: Bool, basePath: [CodingKey]) {
        self.optionsPtr = .allocate(capacity: 1)
        self.optionsPtr.initialize(to: options)
        self.overflowPathPtr = .allocate(capacity: 1)
        self.overflowPathPtr.initialize(to: [])
        self.basePathPtr = .allocate(capacity: 1)
        self.basePathPtr.initialize(to: basePath)
        self.inlinePath = .allocate(capacity: _inlinePathCapacity)
        self.iterStack = .allocate(capacity: _inlineIterCapacity)
        self.statePtr = .allocate(capacity: 1)
        self.statePtr.initialize(to: _DecoderState(
            optionsPtr: UnsafePointer(optionsPtr),
            canReparseRaw: canReparseRaw,
            inlinePath: inlinePath,
            overflowPathPtr: overflowPathPtr,
            iterStack: iterStack,
            basePathPtr: UnsafePointer(basePathPtr)
        ))
    }

    deinit {
        statePtr.pointee.deinitializeAll()
        statePtr.deinitialize(count: 1)
        statePtr.deallocate()
        inlinePath.deallocate()
        iterStack.deallocate()
        basePathPtr.deinitialize(count: 1)
        basePathPtr.deallocate()
        overflowPathPtr.deinitialize(count: 1)
        overflowPathPtr.deallocate()
        optionsPtr.deinitialize(count: 1)
        optionsPtr.deallocate()
    }
}

/// Wrapper returned by `superDecoder()` so the detached state lives as long as the returned `Decoder`.
private struct _SuperJSONDecoder: Decoder {
    let storage: _DetachedDecoderState
    let valuePtr: UnsafeMutablePointer<yyjson_val>?

    var codingPath: [CodingKey] { storage.statePtr.pointee.buildCodingPath() }
    var userInfo: [CodingUserInfoKey: Any] { storage.statePtr.pointee.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        try _JSONDecoder(state: storage.statePtr, valuePtr: valuePtr).container(keyedBy: type)
    }

    func unkeyedContainer() throws -> UnkeyedDecodingContainer {
        try _JSONDecoder(state: storage.statePtr, valuePtr: valuePtr).unkeyedContainer()
    }

    func singleValueContainer() throws -> SingleValueDecodingContainer {
        _SuperSingleValueContainer(storage: storage, valuePtr: valuePtr)
    }
}

private struct _SuperSingleValueContainer: SingleValueDecodingContainer {
    let storage: _DetachedDecoderState
    let valuePtr: UnsafeMutablePointer<yyjson_val>?

    @inline(__always)
    private var inner: _JSONDecoder { _JSONDecoder(state: storage.statePtr, valuePtr: valuePtr) }

    var codingPath: [CodingKey] { inner.codingPath }
    func decodeNil() -> Bool { inner.decodeNil() }
    func decode(_ type: Bool.Type) throws -> Bool { try inner.decode(type) }
    func decode(_ type: String.Type) throws -> String { try inner.decode(type) }
    func decode(_ type: Double.Type) throws -> Double { try inner.decode(type) }
    func decode(_ type: Float.Type) throws -> Float { try inner.decode(type) }
    func decode(_ type: Int.Type) throws -> Int { try inner.decode(type) }
    func decode(_ type: Int8.Type) throws -> Int8 { try inner.decode(type) }
    func decode(_ type: Int16.Type) throws -> Int16 { try inner.decode(type) }
    func decode(_ type: Int32.Type) throws -> Int32 { try inner.decode(type) }
    func decode(_ type: Int64.Type) throws -> Int64 { try inner.decode(type) }
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, macCatalyst 18.0, visionOS 2.0, *)
    func decode(_ type: Int128.Type) throws -> Int128 { try inner.decode(type) }
    func decode(_ type: UInt.Type) throws -> UInt { try inner.decode(type) }
    func decode(_ type: UInt8.Type) throws -> UInt8 { try inner.decode(type) }
    func decode(_ type: UInt16.Type) throws -> UInt16 { try inner.decode(type) }
    func decode(_ type: UInt32.Type) throws -> UInt32 { try inner.decode(type) }
    func decode(_ type: UInt64.Type) throws -> UInt64 { try inner.decode(type) }
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, macCatalyst 18.0, visionOS 2.0, *)
    func decode(_ type: UInt128.Type) throws -> UInt128 { try inner.decode(type) }
    func decode<T: Decodable>(_ type: T.Type) throws -> T { try inner.decode(type) }
}

// MARK: - Fast Pure-Swift ISO-8601 Parser (RFC 3339 / Foundation .withInternetDateTime)

@inline(__always)
private func _parseTwoDigits(_ p: UnsafePointer<UInt8>, _ offset: Int) -> Int {
    let d0 = Int(p[offset]) &- 48
    let d1 = Int(p[offset &+ 1]) &- 48
    if (d0 | d1) < 0 || d0 > 9 || d1 > 9 { return -1 }
    return d0 &* 10 &+ d1
}

@inline(__always)
private func _parseFourDigits(_ p: UnsafePointer<UInt8>, _ offset: Int) -> Int {
    let d0 = Int(p[offset]) &- 48
    let d1 = Int(p[offset &+ 1]) &- 48
    let d2 = Int(p[offset &+ 2]) &- 48
    let d3 = Int(p[offset &+ 3]) &- 48
    if (d0 | d1 | d2 | d3) < 0 || d0 > 9 || d1 > 9 || d2 > 9 || d3 > 9 { return -1 }
    return d0 &* 1000 &+ d1 &* 100 &+ d2 &* 10 &+ d3
}

/// Fast path for strict Internet Date-Time ISO-8601 (`YYYY-MM-DDTHH:MM:SSZ` or `±HH:MM`).
/// Returns `nil` for any other format so the caller falls back to `_iso8601Formatter`.
@inline(__always)
private func _parseFastISO8601(_ ptr: UnsafePointer<UInt8>, count: Int) -> Date? {
    // 20 bytes: YYYY-MM-DDTHH:MM:SSZ
    // 25 bytes: YYYY-MM-DDTHH:MM:SS+HH:MM or -HH:MM
    guard count == 20 || count == 25 else { return nil }
    guard ptr[4] == 0x2D, ptr[7] == 0x2D, ptr[10] == 0x54, ptr[13] == 0x3A, ptr[16] == 0x3A else {
        return nil
    }
    let year = _parseFourDigits(ptr, 0)
    let month = _parseTwoDigits(ptr, 5)
    let day = _parseTwoDigits(ptr, 8)
    let hour = _parseTwoDigits(ptr, 11)
    let minute = _parseTwoDigits(ptr, 14)
    let second = _parseTwoDigits(ptr, 17)
    guard year >= 0, month >= 1, month <= 12, day >= 1,
          hour >= 0, hour <= 23, minute >= 0, minute <= 59, second >= 0, second <= 59 else {
        return nil
    }

    let maxDay: Int
    switch month {
    case 1, 3, 5, 7, 8, 10, 12: maxDay = 31
    case 4, 6, 9, 11: maxDay = 30
    default:
        let isLeap = (year % 4 == 0) && (year % 100 != 0 || year % 400 == 0)
        maxDay = isLeap ? 29 : 28
    }
    guard day <= maxDay else { return nil }

    let tzOffsetSeconds: Int
    let tzByte = ptr[19]
    if count == 20 {
        guard tzByte == 0x5A else { return nil } // 'Z'
        tzOffsetSeconds = 0
    } else {
        guard (tzByte == 0x2B || tzByte == 0x2D), ptr[22] == 0x3A else { return nil }
        let tzHour = _parseTwoDigits(ptr, 20)
        let tzMin = _parseTwoDigits(ptr, 23)
        guard tzHour >= 0, tzHour <= 23, tzMin >= 0, tzMin <= 59 else { return nil }
        let mag = tzHour &* 3600 &+ tzMin &* 60
        tzOffsetSeconds = tzByte == 0x2B ? mag : -mag
    }

    // Howard Hinnant's civil-from-days inverse (days since 1970-01-01).
    let y = year &- (month <= 2 ? 1 : 0)
    let era = (y >= 0 ? y : y &- 399) / 400
    let yoe = y &- era &* 400
    let doy = (153 &* (month &+ (month > 2 ? -3 : 9)) &+ 2) / 5 &+ day &- 1
    let doe = yoe &* 365 &+ yoe / 4 &- yoe / 100 &+ doy
    let days = era &* 146097 &+ doe &- 719468
    let totalSeconds = Int64(days) &* 86400 &+ Int64(hour) &* 3600 &+ Int64(minute) &* 60 &+ Int64(second) &- Int64(tzOffsetSeconds)
    return Date(timeIntervalSince1970: Double(totalSeconds))
}

// MARK: - JSONDecoderImpl Entry Points

enum JSONDecoderImpl {
    @inline(__always)
    static func decodeRoot<T: Decodable>(
        _ type: T.Type,
        rootPtr: UnsafeMutablePointer<yyjson_val>?,
        options: ReerJSONDecoder.Options,
        canReparseRaw: Bool
    ) throws -> T {
        try withDecoderState(options: options, canReparseRaw: canReparseRaw) { state in
            let decoder = _JSONDecoder(state: state, valuePtr: rootPtr)
            return try decoder.unbox(JSON(pointer: rootPtr), as: type, additionalKey: _CodingKey?.none)
        }
    }

    // Every record is a root with an empty coding path. Reuse the temporary
    // path and iterator buffers across the batch, keeping the trees alive
    // until all their borrowed pointers have been decoded.
    static func decodeStream<T: Decodable>(
        _ type: T.Type, from values: [JSONValue], options: ReerJSONDecoder.Options
    ) throws -> [T] {
        guard !values.isEmpty else { return [] }
        defer { withExtendedLifetime(values) {} }
        return try withDecoderState(options: options, canReparseRaw: false) { state in
            try values.map { value in
                let decoder = _JSONDecoder(state: state, valuePtr: value.node.pointer)
                return try decoder.unbox(value.node, as: type, additionalKey: _CodingKey?.none)
            }
        }
    }

    @inline(__always)
    private static func withDecoderState<R>(
        options: ReerJSONDecoder.Options, canReparseRaw: Bool,
        _ body: (UnsafeMutablePointer<_DecoderState>) throws -> R
    ) rethrows -> R {
        var optionsCopy = options
        var overflowPath: [_PathStep] = []
        return try withUnsafePointer(to: &optionsCopy) { optionsPtr in
            try withUnsafeMutablePointer(to: &overflowPath) { overflowPtr in
                try withUnsafeTemporaryAllocation(of: _PathStep.self, capacity: _inlinePathCapacity) { pathBuf in
                    try withUnsafeTemporaryAllocation(of: yyjson_obj_iter.self, capacity: _inlineIterCapacity) { iterBuf in
                        var state = _DecoderState(
                            optionsPtr: optionsPtr,
                            canReparseRaw: canReparseRaw,
                            inlinePath: pathBuf.baseAddress!,
                            overflowPathPtr: overflowPtr,
                            iterStack: iterBuf.baseAddress!
                        )
                        defer { state.deinitializeAll() }
                        return try withUnsafeMutablePointer(to: &state, body)
                    }
                }
            }
        }
    }

    #if !os(Linux)
    @available(macOS 12, iOS 15, tvOS 15, watchOS 8, visionOS 1, *)
    @inline(__always)
    static func decodeRoot<T: DecodableWithConfiguration>(
        _ type: T.Type,
        rootPtr: UnsafeMutablePointer<yyjson_val>?,
        options: ReerJSONDecoder.Options,
        configuration: T.DecodingConfiguration,
        canReparseRaw: Bool
    ) throws -> T {
        try withDecoderState(options: options, canReparseRaw: canReparseRaw) { state in
            let decoder = _JSONDecoder(state: state, valuePtr: rootPtr)
            return try type.init(from: decoder, configuration: configuration)
        }
    }
    #endif
}

// MARK: - _JSONDecoder (16 bytes: fits inline in `any Decoder` existential — zero heap allocation, zero ARC)

private struct _JSONDecoder: Decoder {
    let state: UnsafeMutablePointer<_DecoderState>
    let valuePtr: UnsafeMutablePointer<yyjson_val>?

    @inline(__always)
    var topValue: JSON { JSON(pointer: valuePtr) }

    var codingPath: [CodingKey] {
        state.pointee.buildCodingPath()
    }

    var userInfo: [CodingUserInfoKey: Any] {
        state.pointee.userInfo
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        if yyjson_is_obj(valuePtr) {
            if state.pointee.isDefaultKeys {
                let iterPtr = state.pointee.allocObjIter(for: valuePtr)
                let container = DefaultKeyedDecodingContainer<Key>(state: state, objectPtr: valuePtr, iterPtr: iterPtr)
                return KeyedDecodingContainer(container)
            } else {
                let container = try PreTransformKeyedDecodingContainer<Key>(state: state, objectPtr: valuePtr)
                return KeyedDecodingContainer(container)
            }
        }
        return try throwContainerError(keyedBy: type)
    }

    @inline(never)
    private func throwContainerError<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        if yyjson_is_null(valuePtr) {
            throw DecodingError.valueNotFound([String: Any].self, DecodingError.Context(
                codingPath: codingPath,
                debugDescription: "Cannot get keyed decoding container -- found null value instead"
            ))
        }
        throw DecodingError.typeMismatch([String: Any].self, DecodingError.Context(
            codingPath: codingPath,
            debugDescription: "Expected to decode Dictionary<String, Any> but found \(topValue.debugDataTypeDescription) instead."
        ))
    }

    func unkeyedContainer() throws -> UnkeyedDecodingContainer {
        if yyjson_is_arr(valuePtr) {
            return JSONUnkeyedDecodingContainer(state: state, arrayPtr: valuePtr)
        }
        return try throwUnkeyedContainerError()
    }

    @inline(never)
    private func throwUnkeyedContainerError() throws -> UnkeyedDecodingContainer {
        if yyjson_is_null(valuePtr) {
            throw DecodingError.valueNotFound([Any].self, DecodingError.Context(
                codingPath: codingPath,
                debugDescription: "Cannot get unkeyed decoding container -- found null value instead"
            ))
        }
        throw DecodingError.typeMismatch([Any].self, DecodingError.Context(
            codingPath: codingPath,
            debugDescription: "Expected to decode Array<Any> but found \(topValue.debugDataTypeDescription) instead."
        ))
    }

    func singleValueContainer() throws -> SingleValueDecodingContainer {
        return self
    }

    @inline(never)
    func createTypeMismatchError(type: Any.Type, for path: [CodingKey], value: JSON) -> DecodingError {
        let typeName: String
        if type == Bool.self { typeName = "Bool" }
        else if type == Double.self { typeName = "Double" }
        else if type == String.self { typeName = "String" }
        else if type == Int.self { typeName = "Int" }
        else if type == Float.self { typeName = "Float" }
        else if type == [String: Any].self { typeName = "Dictionary<String, Any>" }
        else if type == [Any].self { typeName = "Array<Any>" }
        else { typeName = "\(type)" }
        return DecodingError.typeMismatch(type, .init(
            codingPath: path,
            debugDescription: "Expected to decode \(typeName) but found \(value.debugDataTypeDescription) instead."
        ))
    }

    @inline(__always)
    func checkNotNull<T>(
        _ value: JSON,
        expectedType: T.Type,
        additionalKey: (some CodingKey)? = nil
    ) throws {
        if yyjson_is_null(value.pointer) {
            throw throwValueNotFound(expectedType, additionalKey: additionalKey)
        }
    }

    @inline(never)
    private func throwValueNotFound<T>(_ expectedType: T.Type, additionalKey: (some CodingKey)?) -> DecodingError {
        DecodingError.valueNotFound(expectedType, DecodingError.Context(
            codingPath: state.pointee.buildCodingPath(appending: additionalKey),
            debugDescription: "Cannot get value of type \(expectedType) -- found null value instead"
        ))
    }

    // MARK: - Unboxing

    @inline(__always)
    func unbox<T: Decodable>(
        _ value: JSON,
        as type: T.Type,
        additionalKey: (some CodingKey)? = nil
    ) throws -> T {
        if type == Date.self {
            return try unboxDate(from: value, additionalKey: additionalKey) as! T
        }
        if type == Data.self {
            return try unboxData(from: value, additionalKey: additionalKey) as! T
        }
        if type == URL.self {
            return try unboxURL(from: value, additionalKey: additionalKey) as! T
        }
        if type == Decimal.self {
            return try unboxDecimal(from: value, additionalKey: additionalKey) as! T
        }
        if !state.pointee.isDefaultKeys, let dictType = type as? StringDecodableDictionary.Type {
            return try unboxDictionary(from: value, as: dictType, additionalKey: additionalKey)
        }
        // High-frequency dictionary fast paths (single-pass yyjson_obj_iter -> Dictionary, skipping allKeys allocation).
        if type == [String: Int].self {
            return try unboxIntDictionary(from: value.pointer, additionalKey: additionalKey) as! T
        }
        if type == [String: String].self {
            return try unboxStringDictionary(from: value.pointer, additionalKey: additionalKey) as! T
        }
        if type == [String: Double].self {
            return try unboxDoubleDictionary(from: value.pointer, additionalKey: additionalKey) as! T
        }
        if type == [String: Bool].self {
            return try unboxBoolDictionary(from: value.pointer, additionalKey: additionalKey) as! T
        }
        if type == [String: Int64].self {
            return try unboxInt64Dictionary(from: value.pointer, additionalKey: additionalKey) as! T
        }
        if type == [String: [Int64]].self {
            return try unboxInt64ArrayDictionary(from: value.pointer, additionalKey: additionalKey) as! T
        }
        // High-frequency array fast paths (including nested Double arrays for GeoJSON/numeric payloads).
        if type == [Double].self {
            return try unboxDoubleArray(from: value.pointer, additionalKey: additionalKey) as! T
        }
        if type == [[Double]].self {
            return try unboxDoubleArray2D(from: value.pointer, additionalKey: additionalKey) as! T
        }
        if type == [[[Double]]].self {
            return try unboxDoubleArray3D(from: value.pointer, additionalKey: additionalKey) as! T
        }
        if type == [String].self {
            return try unboxStringArray(from: value.pointer, additionalKey: additionalKey) as! T
        }
        if type == [Int].self {
            return try unboxIntegerArray(from: value.pointer, as: Int.self, additionalKey: additionalKey) as! T
        }
        if type == [Float].self {
            return try unboxFloatArray(from: value.pointer, additionalKey: additionalKey) as! T
        }
        if type == [Bool].self {
            return try unboxBoolArray(from: value.pointer, additionalKey: additionalKey) as! T
        }
        if type == [Int8].self {
            return try unboxIntegerArray(from: value.pointer, as: Int8.self, additionalKey: additionalKey) as! T
        }
        if type == [Int16].self {
            return try unboxIntegerArray(from: value.pointer, as: Int16.self, additionalKey: additionalKey) as! T
        }
        if type == [Int32].self {
            return try unboxIntegerArray(from: value.pointer, as: Int32.self, additionalKey: additionalKey) as! T
        }
        if type == [Int64].self {
            return try unboxIntegerArray(from: value.pointer, as: Int64.self, additionalKey: additionalKey) as! T
        }
        if type == [UInt].self {
            return try unboxIntegerArray(from: value.pointer, as: UInt.self, additionalKey: additionalKey) as! T
        }
        if type == [UInt8].self {
            return try unboxIntegerArray(from: value.pointer, as: UInt8.self, additionalKey: additionalKey) as! T
        }
        if type == [UInt16].self {
            return try unboxIntegerArray(from: value.pointer, as: UInt16.self, additionalKey: additionalKey) as! T
        }
        if type == [UInt32].self {
            return try unboxIntegerArray(from: value.pointer, as: UInt32.self, additionalKey: additionalKey) as! T
        }
        if type == [UInt64].self {
            return try unboxIntegerArray(from: value.pointer, as: UInt64.self, additionalKey: additionalKey) as! T
        }

        let savedIterTop = state.pointee.iterTop
        if let key = additionalKey {
            state.pointee.pushKey(key)
        }
        defer {
            if additionalKey != nil {
                state.pointee.popPath()
            }
            state.pointee.iterTop = savedIterTop
        }
        return try type.init(from: _JSONDecoder(state: state, valuePtr: value.pointer))
    }

    @inline(__always)
    func unboxWithIndex<T: Decodable>(
        _ value: JSON,
        as type: T.Type,
        index: Int
    ) throws -> T {
        if type == Date.self {
            return try unboxDate(from: value, additionalKey: _CodingKey(index: index)) as! T
        }
        if type == Data.self {
            return try unboxData(from: value, additionalKey: _CodingKey(index: index)) as! T
        }
        if type == URL.self {
            return try unboxURL(from: value, additionalKey: _CodingKey(index: index)) as! T
        }
        if type == Decimal.self {
            return try unboxDecimal(from: value, additionalKey: _CodingKey(index: index)) as! T
        }
        if type == [Double].self {
            return try unboxDoubleArray(from: value.pointer, additionalIndex: index) as! T
        }
        if type == [[Double]].self {
            return try unboxDoubleArray2D(from: value.pointer, additionalIndex: index) as! T
        }
        if type == [[[Double]]].self {
            return try unboxDoubleArray3D(from: value.pointer, additionalIndex: index) as! T
        }
        if type == [String].self {
            return try unboxStringArray(from: value.pointer, additionalIndex: index) as! T
        }
        if type == [Int].self {
            return try unboxIntegerArray(from: value.pointer, as: Int.self, additionalIndex: index) as! T
        }
        if !state.pointee.isDefaultKeys, let dictType = type as? StringDecodableDictionary.Type {
            return try unboxDictionary(from: value, as: dictType, additionalKey: _CodingKey(index: index))
        }
        if type == [Float].self {
            return try unboxFloatArray(from: value.pointer, additionalIndex: index) as! T
        }
        if type == [Bool].self {
            return try unboxBoolArray(from: value.pointer, additionalIndex: index) as! T
        }

        let savedIterTop = state.pointee.iterTop
        state.pointee.pushIndex(index)
        defer {
            state.pointee.popPath()
            state.pointee.iterTop = savedIterTop
        }
        return try type.init(from: _JSONDecoder(state: state, valuePtr: value.pointer))
    }

    // MARK: - Specialized Array Fast Paths (Zero Path Allocation, Direct Buffer Fill)

    // MARK: - Bulk Dictionary Fast Paths (Single-Pass yyjson_obj_iter)

    @inline(never)
    private func unboxIntDictionary(
        from ptr: UnsafeMutablePointer<yyjson_val>?,
        additionalKey: (some CodingKey)?
    ) throws -> [String: Int] {
        guard yyjson_is_obj(ptr) else {
            if yyjson_is_null(ptr) {
                throw DecodingError.valueNotFound([String: Int].self, .init(
                    codingPath: state.pointee.buildCodingPath(appending: additionalKey),
                    debugDescription: "Cannot get keyed decoding container -- found null value instead"
                ))
            }
            throw createTypeMismatchError(type: [String: Int].self, for: state.pointee.buildCodingPath(appending: additionalKey), value: JSON(pointer: ptr))
        }
        let count = yyjson_obj_size(ptr)
        if count == 0 { return [:] }
        var dict = Dictionary<String, Int>(minimumCapacity: count)
        let json5 = state.pointee.json5
        var iter = yyjson_obj_iter()
        yyjson_obj_iter_init(ptr, &iter)
        while let kPtr = yyjson_obj_iter_next(&iter) {
            let vPtr = yyjson_obj_iter_get_val(kPtr)
            guard let keyStr = json5 ? JSON(pointer: kPtr).stringWhenJSON5 : JSON(pointer: kPtr).string else {
                throw createTypeMismatchError(type: String.self, for: state.pointee.buildCodingPath(appending: additionalKey), value: JSON(pointer: kPtr))
            }
            if _fastPath(yyjson_is_sint(vPtr)) {
                dict[keyStr] = Int(unsafe_yyjson_get_sint(vPtr))
            } else if _fastPath(yyjson_is_uint(vPtr)) {
                let u = unsafe_yyjson_get_uint(vPtr)
                if _fastPath(u <= UInt64(Int.max)) {
                    dict[keyStr] = Int(u)
                } else {
                    if let ak = additionalKey { state.pointee.pushKey(ak) }
                    defer { if additionalKey != nil { state.pointee.popPath() } }
                    let jv = JSON(pointer: vPtr)
                    if let iv: Int = jv.integer() { dict[keyStr] = iv }
                    else { throw throwIntegerError(jv, expectedType: Int.self, additionalKey: _CodingKey(stringValue: keyStr), additionalIndex: nil, elementIndex: nil) }
                }
            } else {
                if let ak = additionalKey { state.pointee.pushKey(ak) }
                defer { if additionalKey != nil { state.pointee.popPath() } }
                let jv = JSON(pointer: vPtr)
                try checkNotNull(jv, expectedType: Int.self, additionalKey: _CodingKey(stringValue: keyStr))
                if let iv: Int = jv.integer() { dict[keyStr] = iv }
                else { throw throwIntegerError(jv, expectedType: Int.self, additionalKey: _CodingKey(stringValue: keyStr), additionalIndex: nil, elementIndex: nil) }
            }
        }
        return dict
    }

    @inline(never)
    private func unboxInt64Dictionary(
        from ptr: UnsafeMutablePointer<yyjson_val>?,
        additionalKey: (some CodingKey)?
    ) throws -> [String: Int64] {
        guard yyjson_is_obj(ptr) else {
            if yyjson_is_null(ptr) {
                throw DecodingError.valueNotFound([String: Int64].self, .init(
                    codingPath: state.pointee.buildCodingPath(appending: additionalKey),
                    debugDescription: "Cannot get keyed decoding container -- found null value instead"
                ))
            }
            throw createTypeMismatchError(type: [String: Int64].self, for: state.pointee.buildCodingPath(appending: additionalKey), value: JSON(pointer: ptr))
        }
        let count = yyjson_obj_size(ptr)
        if count == 0 { return [:] }
        var dict = Dictionary<String, Int64>(minimumCapacity: count)
        let json5 = state.pointee.json5
        var iter = yyjson_obj_iter()
        yyjson_obj_iter_init(ptr, &iter)
        while let kPtr = yyjson_obj_iter_next(&iter) {
            let vPtr = yyjson_obj_iter_get_val(kPtr)
            guard let keyStr = json5 ? JSON(pointer: kPtr).stringWhenJSON5 : JSON(pointer: kPtr).string else {
                throw createTypeMismatchError(type: String.self, for: state.pointee.buildCodingPath(appending: additionalKey), value: JSON(pointer: kPtr))
            }
            if _fastPath(yyjson_is_sint(vPtr)) {
                dict[keyStr] = unsafe_yyjson_get_sint(vPtr)
            } else if _fastPath(yyjson_is_uint(vPtr)) {
                let u = unsafe_yyjson_get_uint(vPtr)
                if _fastPath(u <= UInt64(Int64.max)) {
                    dict[keyStr] = Int64(u)
                } else {
                    if let ak = additionalKey { state.pointee.pushKey(ak) }
                    defer { if additionalKey != nil { state.pointee.popPath() } }
                    let jv = JSON(pointer: vPtr)
                    if let iv: Int64 = jv.integer() { dict[keyStr] = iv }
                    else { throw throwIntegerError(jv, expectedType: Int64.self, additionalKey: _CodingKey(stringValue: keyStr), additionalIndex: nil, elementIndex: nil) }
                }
            } else {
                if let ak = additionalKey { state.pointee.pushKey(ak) }
                defer { if additionalKey != nil { state.pointee.popPath() } }
                let jv = JSON(pointer: vPtr)
                try checkNotNull(jv, expectedType: Int64.self, additionalKey: _CodingKey(stringValue: keyStr))
                if let iv: Int64 = jv.integer() { dict[keyStr] = iv }
                else { throw throwIntegerError(jv, expectedType: Int64.self, additionalKey: _CodingKey(stringValue: keyStr), additionalIndex: nil, elementIndex: nil) }
            }
        }
        return dict
    }

    @inline(never)
    private func unboxStringDictionary(
        from ptr: UnsafeMutablePointer<yyjson_val>?,
        additionalKey: (some CodingKey)?
    ) throws -> [String: String] {
        guard yyjson_is_obj(ptr) else {
            if yyjson_is_null(ptr) {
                throw DecodingError.valueNotFound([String: String].self, .init(
                    codingPath: state.pointee.buildCodingPath(appending: additionalKey),
                    debugDescription: "Cannot get keyed decoding container -- found null value instead"
                ))
            }
            throw createTypeMismatchError(type: [String: String].self, for: state.pointee.buildCodingPath(appending: additionalKey), value: JSON(pointer: ptr))
        }
        let count = yyjson_obj_size(ptr)
        if count == 0 { return [:] }
        var dict = Dictionary<String, String>(minimumCapacity: count)
        let json5 = state.pointee.json5
        var iter = yyjson_obj_iter()
        yyjson_obj_iter_init(ptr, &iter)
        while let kPtr = yyjson_obj_iter_next(&iter) {
            let vPtr = yyjson_obj_iter_get_val(kPtr)
            guard let keyStr = json5 ? JSON(pointer: kPtr).stringWhenJSON5 : JSON(pointer: kPtr).string else {
                throw createTypeMismatchError(type: String.self, for: state.pointee.buildCodingPath(appending: additionalKey), value: JSON(pointer: kPtr))
            }
            if _fastPath(yyjson_is_str(vPtr)), let valStr = json5 ? JSON(pointer: vPtr).stringWhenJSON5 : JSON(pointer: vPtr).string {
                dict[keyStr] = valStr
            } else {
                if let ak = additionalKey { state.pointee.pushKey(ak) }
                defer { if additionalKey != nil { state.pointee.popPath() } }
                let valJSON = JSON(pointer: vPtr)
                try checkNotNull(valJSON, expectedType: String.self, additionalKey: _CodingKey(stringValue: keyStr))
                throw createTypeMismatchError(type: String.self, for: state.pointee.buildCodingPath(appending: _CodingKey(stringValue: keyStr)), value: valJSON)
            }
        }
        return dict
    }

    @inline(never)
    private func unboxDoubleDictionary(
        from ptr: UnsafeMutablePointer<yyjson_val>?,
        additionalKey: (some CodingKey)?
    ) throws -> [String: Double] {
        guard yyjson_is_obj(ptr) else {
            if yyjson_is_null(ptr) {
                throw DecodingError.valueNotFound([String: Double].self, .init(
                    codingPath: state.pointee.buildCodingPath(appending: additionalKey),
                    debugDescription: "Cannot get keyed decoding container -- found null value instead"
                ))
            }
            throw createTypeMismatchError(type: [String: Double].self, for: state.pointee.buildCodingPath(appending: additionalKey), value: JSON(pointer: ptr))
        }
        let count = yyjson_obj_size(ptr)
        if count == 0 { return [:] }
        var dict = Dictionary<String, Double>(minimumCapacity: count)
        let json5 = state.pointee.json5
        var iter = yyjson_obj_iter()
        yyjson_obj_iter_init(ptr, &iter)
        while let kPtr = yyjson_obj_iter_next(&iter) {
            let vPtr = yyjson_obj_iter_get_val(kPtr)
            guard let keyStr = json5 ? JSON(pointer: kPtr).stringWhenJSON5 : JSON(pointer: kPtr).string else {
                throw createTypeMismatchError(type: String.self, for: state.pointee.buildCodingPath(appending: additionalKey), value: JSON(pointer: kPtr))
            }
            if _fastPath(yyjson_is_real(vPtr)) {
                let v = unsafe_yyjson_get_real(vPtr)
                if _fastPath(v.isFinite || json5) {
                    dict[keyStr] = v
                    continue
                }
            } else if yyjson_is_sint(vPtr) {
                dict[keyStr] = Double(unsafe_yyjson_get_sint(vPtr))
                continue
            } else if yyjson_is_uint(vPtr) {
                dict[keyStr] = Double(unsafe_yyjson_get_uint(vPtr))
                continue
            }
            if let ak = additionalKey { state.pointee.pushKey(ak) }
            defer { if additionalKey != nil { state.pointee.popPath() } }
            dict[keyStr] = try unboxDouble(from: JSON(pointer: vPtr), additionalKey: _CodingKey(stringValue: keyStr))
        }
        return dict
    }

    @inline(never)
    private func unboxBoolDictionary(
        from ptr: UnsafeMutablePointer<yyjson_val>?,
        additionalKey: (some CodingKey)?
    ) throws -> [String: Bool] {
        guard yyjson_is_obj(ptr) else {
            if yyjson_is_null(ptr) {
                throw DecodingError.valueNotFound([String: Bool].self, .init(
                    codingPath: state.pointee.buildCodingPath(appending: additionalKey),
                    debugDescription: "Cannot get keyed decoding container -- found null value instead"
                ))
            }
            throw createTypeMismatchError(type: [String: Bool].self, for: state.pointee.buildCodingPath(appending: additionalKey), value: JSON(pointer: ptr))
        }
        let count = yyjson_obj_size(ptr)
        if count == 0 { return [:] }
        var dict = Dictionary<String, Bool>(minimumCapacity: count)
        let json5 = state.pointee.json5
        var iter = yyjson_obj_iter()
        yyjson_obj_iter_init(ptr, &iter)
        while let kPtr = yyjson_obj_iter_next(&iter) {
            let vPtr = yyjson_obj_iter_get_val(kPtr)
            guard let keyStr = json5 ? JSON(pointer: kPtr).stringWhenJSON5 : JSON(pointer: kPtr).string else {
                throw createTypeMismatchError(type: String.self, for: state.pointee.buildCodingPath(appending: additionalKey), value: JSON(pointer: kPtr))
            }
            if _fastPath(yyjson_is_bool(vPtr)) {
                dict[keyStr] = unsafe_yyjson_get_bool(vPtr)
            } else {
                if let ak = additionalKey { state.pointee.pushKey(ak) }
                defer { if additionalKey != nil { state.pointee.popPath() } }
                let valJSON = JSON(pointer: vPtr)
                try checkNotNull(valJSON, expectedType: Bool.self, additionalKey: _CodingKey(stringValue: keyStr))
                throw createTypeMismatchError(type: Bool.self, for: state.pointee.buildCodingPath(appending: _CodingKey(stringValue: keyStr)), value: valJSON)
            }
        }
        return dict
    }

    @inline(never)
    private func unboxInt64ArrayDictionary(
        from ptr: UnsafeMutablePointer<yyjson_val>?,
        additionalKey: (some CodingKey)?
    ) throws -> [String: [Int64]] {
        guard yyjson_is_obj(ptr) else {
            if yyjson_is_null(ptr) {
                throw DecodingError.valueNotFound([String: [Int64]].self, .init(
                    codingPath: state.pointee.buildCodingPath(appending: additionalKey),
                    debugDescription: "Cannot get keyed decoding container -- found null value instead"
                ))
            }
            throw createTypeMismatchError(type: [String: [Int64]].self, for: state.pointee.buildCodingPath(appending: additionalKey), value: JSON(pointer: ptr))
        }
        let count = yyjson_obj_size(ptr)
        if count == 0 { return [:] }
        var dict = Dictionary<String, [Int64]>(minimumCapacity: count)
        let json5 = state.pointee.json5
        var iter = yyjson_obj_iter()
        yyjson_obj_iter_init(ptr, &iter)
        while let kPtr = yyjson_obj_iter_next(&iter) {
            let vPtr = yyjson_obj_iter_get_val(kPtr)
            guard let keyStr = json5 ? JSON(pointer: kPtr).stringWhenJSON5 : JSON(pointer: kPtr).string else {
                throw createTypeMismatchError(type: String.self, for: state.pointee.buildCodingPath(appending: additionalKey), value: JSON(pointer: kPtr))
            }
            dict[keyStr] = try unboxIntegerArray(from: vPtr, as: Int64.self, additionalKey: _CodingKey(stringValue: keyStr))
        }
        return dict
    }

    @inline(__always)
    private func unboxDoubleArray(
        from ptr: UnsafeMutablePointer<yyjson_val>?,
        additionalKey: (some CodingKey)? = _CodingKey?.none,
        additionalIndex: Int? = nil
    ) throws -> [Double] {
        guard yyjson_is_arr(ptr) else {
            throw tryArrayError(ptr, expectedType: [Double].self, additionalKey: additionalKey, additionalIndex: additionalIndex)
        }
        let count = Int(yyjson_arr_size(ptr))
        if count == 0 { return [] }
        let json5 = state.pointee.json5
        return try Array<Double>(unsafeUninitializedCapacity: count) { buf, initializedCount in
            var cur = yyjson_arr_get_first(ptr)
            var i = 0
            while i < count {
                if yyjson_is_real(cur) {
                    let v = unsafe_yyjson_get_real(cur)
                    if _fastPath(v.isFinite || json5) {
                        buf[i] = v
                    } else {
                        initializedCount = i
                        throw throwNonFiniteError(JSON(pointer: cur))
                    }
                } else if yyjson_is_sint(cur) {
                    buf[i] = Double(unsafe_yyjson_get_sint(cur))
                } else if yyjson_is_uint(cur) {
                    buf[i] = Double(unsafe_yyjson_get_uint(cur))
                } else {
                    initializedCount = i
                    let val = try unboxFloatingPointSlow(from: JSON(pointer: cur), as: Double.self, additionalKey: additionalKey, additionalIndex: additionalIndex, elementIndex: i)
                    buf[i] = val
                }
                cur = unsafe_yyjson_get_next(cur)
                i &+= 1
            }
            initializedCount = count
        }
    }

    @inline(__always)
    private func unboxDoubleArray2D(
        from ptr: UnsafeMutablePointer<yyjson_val>?,
        additionalKey: (some CodingKey)? = _CodingKey?.none,
        additionalIndex: Int? = nil
    ) throws -> [[Double]] {
        guard yyjson_is_arr(ptr) else {
            throw tryArrayError(ptr, expectedType: [[Double]].self, additionalKey: additionalKey, additionalIndex: additionalIndex)
        }
        let count = Int(yyjson_arr_size(ptr))
        if count == 0 { return [] }
        return try Array<[Double]>(unsafeUninitializedCapacity: count) { buf, initializedCount in
            var cur = yyjson_arr_get_first(ptr)
            var i = 0
            while i < count {
                do {
                    buf.initializeElement(at: i, to: try unboxDoubleArray(from: cur, additionalIndex: i))
                } catch {
                    initializedCount = i
                    throw error
                }
                cur = unsafe_yyjson_get_next(cur)
                i &+= 1
            }
            initializedCount = count
        }
    }

    @inline(__always)
    private func unboxDoubleArray3D(
        from ptr: UnsafeMutablePointer<yyjson_val>?,
        additionalKey: (some CodingKey)? = _CodingKey?.none,
        additionalIndex: Int? = nil
    ) throws -> [[[Double]]] {
        guard yyjson_is_arr(ptr) else {
            throw tryArrayError(ptr, expectedType: [[[Double]]].self, additionalKey: additionalKey, additionalIndex: additionalIndex)
        }
        let count = Int(yyjson_arr_size(ptr))
        if count == 0 { return [] }
        return try Array<[[Double]]>(unsafeUninitializedCapacity: count) { buf, initializedCount in
            var cur = yyjson_arr_get_first(ptr)
            var i = 0
            while i < count {
                do {
                    buf.initializeElement(at: i, to: try unboxDoubleArray2D(from: cur, additionalIndex: i))
                } catch {
                    initializedCount = i
                    throw error
                }
                cur = unsafe_yyjson_get_next(cur)
                i &+= 1
            }
            initializedCount = count
        }
    }

    @inline(__always)
    private func unboxFloatArray(
        from ptr: UnsafeMutablePointer<yyjson_val>?,
        additionalKey: (some CodingKey)? = _CodingKey?.none,
        additionalIndex: Int? = nil
    ) throws -> [Float] {
        guard yyjson_is_arr(ptr) else {
            throw tryArrayError(ptr, expectedType: [Float].self, additionalKey: additionalKey, additionalIndex: additionalIndex)
        }
        let count = Int(yyjson_arr_size(ptr))
        if count == 0 { return [] }
        let json5 = state.pointee.json5
        return try Array<Float>(unsafeUninitializedCapacity: count) { buf, initializedCount in
            var cur = yyjson_arr_get_first(ptr)
            var i = 0
            while i < count {
                if yyjson_is_real(cur) {
                    let v = unsafe_yyjson_get_real(cur)
                    if _fastPath(v.isFinite || json5) {
                        buf[i] = Float(v)
                    } else {
                        initializedCount = i
                        throw throwNonFiniteError(JSON(pointer: cur))
                    }
                } else if yyjson_is_sint(cur) {
                    buf[i] = Float(unsafe_yyjson_get_sint(cur))
                } else if yyjson_is_uint(cur) {
                    buf[i] = Float(unsafe_yyjson_get_uint(cur))
                } else {
                    initializedCount = i
                    let val = try unboxFloatingPointSlow(from: JSON(pointer: cur), as: Float.self, additionalKey: additionalKey, additionalIndex: additionalIndex, elementIndex: i)
                    buf[i] = val
                }
                cur = unsafe_yyjson_get_next(cur)
                i &+= 1
            }
            initializedCount = count
        }
    }

    @inline(__always)
    private func unboxStringArray(
        from ptr: UnsafeMutablePointer<yyjson_val>?,
        additionalKey: (some CodingKey)? = _CodingKey?.none,
        additionalIndex: Int? = nil
    ) throws -> [String] {
        guard yyjson_is_arr(ptr) else {
            throw tryArrayError(ptr, expectedType: [String].self, additionalKey: additionalKey, additionalIndex: additionalIndex)
        }
        let count = Int(yyjson_arr_size(ptr))
        if count == 0 { return [] }
        let json5 = state.pointee.json5
        return try Array<String>(unsafeUninitializedCapacity: count) { buf, initializedCount in
            var cur = yyjson_arr_get_first(ptr)
            var i = 0
            while i < count {
                let elem = JSON(pointer: cur)
                guard let str = json5 ? elem.stringWhenJSON5 : elem.string else {
                    initializedCount = i
                    throw createTypeMismatchError(
                        type: String.self,
                        for: buildElementPath(additionalKey: additionalKey, additionalIndex: additionalIndex, elementIndex: nil),
                        value: elem
                    )
                }
                buf.initializeElement(at: i, to: str)
                cur = unsafe_yyjson_get_next(cur)
                i &+= 1
            }
            initializedCount = count
        }
    }

    @inline(__always)
    private func unboxBoolArray(
        from ptr: UnsafeMutablePointer<yyjson_val>?,
        additionalKey: (some CodingKey)? = _CodingKey?.none,
        additionalIndex: Int? = nil
    ) throws -> [Bool] {
        guard yyjson_is_arr(ptr) else {
            throw tryArrayError(ptr, expectedType: [Bool].self, additionalKey: additionalKey, additionalIndex: additionalIndex)
        }
        let count = Int(yyjson_arr_size(ptr))
        if count == 0 { return [] }
        return try Array<Bool>(unsafeUninitializedCapacity: count) { buf, initializedCount in
            var cur = yyjson_arr_get_first(ptr)
            var i = 0
            while i < count {
                guard yyjson_is_bool(cur) else {
                    initializedCount = i
                    throw createTypeMismatchError(
                        type: Bool.self,
                        for: buildElementPath(additionalKey: additionalKey, additionalIndex: additionalIndex, elementIndex: i),
                        value: JSON(pointer: cur)
                    )
                }
                buf[i] = unsafe_yyjson_get_bool(cur)
                cur = unsafe_yyjson_get_next(cur)
                i &+= 1
            }
            initializedCount = count
        }
    }

    @inline(__always)
    private func unboxIntegerArray<I: FixedWidthInteger>(
        from ptr: UnsafeMutablePointer<yyjson_val>?,
        as type: I.Type,
        additionalKey: (some CodingKey)? = _CodingKey?.none,
        additionalIndex: Int? = nil
    ) throws -> [I] {
        guard yyjson_is_arr(ptr) else {
            throw tryArrayError(ptr, expectedType: [I].self, additionalKey: additionalKey, additionalIndex: additionalIndex)
        }
        let count = Int(yyjson_arr_size(ptr))
        if count == 0 { return [] }
        return try Array<I>(unsafeUninitializedCapacity: count) { buf, initializedCount in
            var cur = yyjson_arr_get_first(ptr)
            var i = 0
            while i < count {
                let elem = JSON(pointer: cur)
                if let intVal: I = elem.integer() {
                    buf[i] = intVal
                } else {
                    initializedCount = i
                    throw throwIntegerError(elem, expectedType: I.self, additionalKey: additionalKey, additionalIndex: additionalIndex, elementIndex: i)
                }
                cur = unsafe_yyjson_get_next(cur)
                i &+= 1
            }
            initializedCount = count
        }
    }

    @inline(never)
    private func buildElementPath(
        additionalKey: (some CodingKey)?,
        additionalIndex: Int?,
        elementIndex: Int?
    ) -> [CodingKey] {
        var path = state.pointee.buildCodingPath()
        if let additionalKey { path.append(additionalKey) }
        if let additionalIndex { path.append(_CodingKey(index: additionalIndex)) }
        if let elementIndex { path.append(_CodingKey(index: elementIndex)) }
        return path
    }

    @inline(never)
    private func tryArrayError<T>(
        _ ptr: UnsafeMutablePointer<yyjson_val>?,
        expectedType: T.Type,
        additionalKey: (some CodingKey)?,
        additionalIndex: Int?
    ) -> DecodingError {
        let path = buildElementPath(additionalKey: additionalKey, additionalIndex: additionalIndex, elementIndex: nil)
        if yyjson_is_null(ptr) {
            return DecodingError.valueNotFound(expectedType, DecodingError.Context(
                codingPath: path,
                debugDescription: "Cannot get value of type \(expectedType) -- found null value instead"
            ))
        }
        return createTypeMismatchError(type: expectedType, for: path, value: JSON(pointer: ptr))
    }

    @inline(never)
    private func throwNonFiniteError(_ value: JSON) -> DecodingError {
        DecodingError.dataCorrupted(.init(
            codingPath: codingPath,
            debugDescription: "Number \(value.debugDataTypeDescription) is not representable in Swift."
        ))
    }

    @inline(never)
    private func unboxFloatingPointSlow<F: BinaryFloatingPoint & LosslessStringConvertible>(
        from value: JSON,
        as type: F.Type,
        additionalKey: (some CodingKey)?,
        additionalIndex: Int?,
        elementIndex: Int?
    ) throws -> F {
        if let numberValue = value.number {
            guard numberValue.isFinite || state.pointee.json5 else {
                throw throwNonFiniteError(value)
            }
            return F(numberValue)
        }
        if case .convertFromString(let posInf, let negInf, let nan) = state.pointee.options.nonConformingFloatDecodingStrategy,
           let string = state.pointee.json5 ? value.stringWhenJSON5 : value.string {
            if string == posInf { return F.infinity }
            if string == negInf { return -F.infinity }
            if string == nan { return F.nan }
        }
        throw createTypeMismatchError(
            type: F.self,
            for: buildElementPath(additionalKey: additionalKey, additionalIndex: additionalIndex, elementIndex: elementIndex),
            value: value
        )
    }

    @inline(never)
    private func throwIntegerError<I: FixedWidthInteger>(
        _ jsonValue: JSON,
        expectedType: I.Type,
        additionalKey: (some CodingKey)?,
        additionalIndex: Int?,
        elementIndex: Int?
    ) -> DecodingError {
        guard jsonValue.isNumber else {
            return createTypeMismatchError(
                type: I.self,
                for: buildElementPath(additionalKey: additionalKey, additionalIndex: additionalIndex, elementIndex: elementIndex),
                value: jsonValue
            )
        }
        return DecodingError.dataCorrupted(.init(
            codingPath: codingPath,
            debugDescription: "Number \(jsonValue.numberValue) is not representable in Swift."
        ))
    }

    // MARK: - Special Foundation Types

    private func unboxDate<K: CodingKey>(from value: JSON, additionalKey: K? = nil) throws -> Date {
        try checkNotNull(value, expectedType: Date.self, additionalKey: additionalKey)
        switch state.pointee.options.dateDecodingStrategy {
        case .deferredToDate:
            let savedIterTop = state.pointee.iterTop
            if let key = additionalKey { state.pointee.pushKey(key) }
            defer {
                if additionalKey != nil { state.pointee.popPath() }
                state.pointee.iterTop = savedIterTop
            }
            return try Date(from: _JSONDecoder(state: state, valuePtr: value.pointer))
        case .secondsSince1970:
            let double = try unboxDouble(from: value, additionalKey: additionalKey)
            return Date(timeIntervalSince1970: double)
        case .millisecondsSince1970:
            let double = try unboxDouble(from: value, additionalKey: additionalKey)
            return Date(timeIntervalSince1970: double / 1000.0)
        case .iso8601:
            if let cStr = yyjson_get_str(value.pointer) {
                let len = yyjson_get_len(value.pointer)
                if !state.pointee.json5 || memchr(cStr, 0, len) == nil {
                    let bytes = UnsafeRawPointer(cStr).assumingMemoryBound(to: UInt8.self)
                    if let fastDate = _parseFastISO8601(bytes, count: len) {
                        return fastDate
                    }
                    let string = String(decoding: UnsafeBufferPointer(start: bytes, count: len), as: UTF8.self)
                    if let date = _iso8601Formatter.date(from: string) {
                        return date
                    }
                    throw DecodingError.dataCorrupted(.init(
                        codingPath: state.pointee.buildCodingPath(appending: additionalKey),
                        debugDescription: "Expected date string to be ISO8601-formatted."
                    ))
                }
            }
            throw createTypeMismatchError(
                type: String.self,
                for: state.pointee.buildCodingPath(appending: additionalKey),
                value: value
            )
        #if canImport(Darwin)
        case .formatted(let formatter):
            let string = try unboxString(from: value, additionalKey: additionalKey)
            guard let date = formatter.date(from: string) else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: state.pointee.buildCodingPath(appending: additionalKey),
                    debugDescription: "Date string does not match format expected by formatter."
                ))
            }
            return date
        #endif
        case .custom(let closure):
            let savedIterTop = state.pointee.iterTop
            if let key = additionalKey { state.pointee.pushKey(key) }
            defer {
                if additionalKey != nil { state.pointee.popPath() }
                state.pointee.iterTop = savedIterTop
            }
            return try closure(_JSONDecoder(state: state, valuePtr: value.pointer))
        @unknown default:
            fatalError()
        }
    }

    private func unboxData<K: CodingKey>(from value: JSON, additionalKey: K? = nil) throws -> Data {
        try checkNotNull(value, expectedType: Data.self, additionalKey: additionalKey)
        switch state.pointee.options.dataDecodingStrategy {
        case .deferredToData:
            let savedIterTop = state.pointee.iterTop
            if let key = additionalKey { state.pointee.pushKey(key) }
            defer {
                if additionalKey != nil { state.pointee.popPath() }
                state.pointee.iterTop = savedIterTop
            }
            return try Data(from: _JSONDecoder(state: state, valuePtr: value.pointer))
        case .base64:
            let string = try unboxString(from: value, additionalKey: additionalKey)
            guard let data = Data(base64Encoded: string) else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: state.pointee.buildCodingPath(appending: additionalKey),
                    debugDescription: "Encountered Data is not valid Base64."
                ))
            }
            return data
        case .custom(let closure):
            let savedIterTop = state.pointee.iterTop
            if let key = additionalKey { state.pointee.pushKey(key) }
            defer {
                if additionalKey != nil { state.pointee.popPath() }
                state.pointee.iterTop = savedIterTop
            }
            return try closure(_JSONDecoder(state: state, valuePtr: value.pointer))
        @unknown default:
            fatalError()
        }
    }

    private func unboxURL<K: CodingKey>(from value: JSON, additionalKey: K? = nil) throws -> URL {
        try checkNotNull(value, expectedType: URL.self, additionalKey: additionalKey)
        let string = try unboxString(from: value, additionalKey: additionalKey)
        guard let url = URL(string: string) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: state.pointee.buildCodingPath(appending: additionalKey),
                debugDescription: "Invalid URL string."
            ))
        }
        return url
    }

    private func unboxDecimal<K: CodingKey>(from value: JSON, additionalKey: K? = nil) throws -> Decimal {
        try checkNotNull(value, expectedType: Decimal.self, additionalKey: additionalKey)
        if let rawString = value.rawString, let decimal = Decimal(string: rawString) {
            return decimal
        }
        if yyjson_is_sint(value.pointer) {
            return Decimal(unsafe_yyjson_get_sint(value.pointer))
        }
        if yyjson_is_uint(value.pointer) {
            return Decimal(unsafe_yyjson_get_uint(value.pointer))
        }
        if yyjson_is_real(value.pointer) {
            // Reparse the document with YYJSON_READ_NUMBER_AS_RAW to preserve exact base-10 Decimal digits.
            if state.pointee.canReparseRaw {
                throw _DecoderFallbackError.needsRawNumbers
            }
            return Decimal(unsafe_yyjson_get_real(value.pointer))
        }
        throw createTypeMismatchError(
            type: Decimal.self,
            for: state.pointee.buildCodingPath(appending: additionalKey),
            value: value
        )
    }

    private func unboxDictionary<T: Decodable, K: CodingKey>(
        from value: JSON,
        as dictType: StringDecodableDictionary.Type,
        additionalKey: K? = nil
    ) throws -> T {
        try checkNotNull(value, expectedType: [String: Any].self, additionalKey: additionalKey)
        guard value.isObject else {
            throw DecodingError.typeMismatch([String: Any].self, .init(
                codingPath: state.pointee.buildCodingPath(appending: additionalKey),
                debugDescription: "Expected to decode \([String: Any].self) but found \(value.debugDataTypeDescription) instead."
            ))
        }

        var result = [String: Any]()
        let objSize = yyjson_obj_size(value.pointer)
        result.reserveCapacity(Int(objSize))

        var iter = yyjson_obj_iter()
        guard yyjson_obj_iter_init(value.pointer, &iter) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: state.pointee.buildCodingPath(appending: additionalKey),
                debugDescription: "Failed to initialize object iterator."
            ))
        }

        let valueType = dictType.elementType
        if let key = additionalKey { state.pointee.pushKey(key) }
        defer { if additionalKey != nil { state.pointee.popPath() } }

        while let keyPtr = yyjson_obj_iter_next(&iter) {
            guard let keyCString = yyjson_get_str(keyPtr) else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: state.pointee.buildCodingPath(),
                    debugDescription: "Object key is not a valid string."
                ))
            }
            let keyLen = yyjson_get_len(keyPtr)
            let key = String(
                decoding: UnsafeBufferPointer(
                    start: UnsafeRawPointer(keyCString).assumingMemoryBound(to: UInt8.self),
                    count: keyLen
                ),
                as: UTF8.self
            )
            guard let valPtr = yyjson_obj_iter_get_val(keyPtr) else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: state.pointee.buildCodingPath(),
                    debugDescription: "Failed to get value for key '\(key)'."
                ))
            }
            let decodedValue = try unbox(JSON(pointer: valPtr), as: valueType, additionalKey: _CodingKey(stringValue: key))
            result[key]._setIfNil(to: decodedValue)
        }
        return result as! T
    }

    // MARK: - Primitive Unboxers

    @inline(__always)
    func unboxString<K: CodingKey>(from value: JSON, additionalKey: K? = nil) throws -> String {
        try checkNotNull(value, expectedType: String.self, additionalKey: additionalKey)
        guard let string = state.pointee.json5 ? value.stringWhenJSON5 : value.string else {
            throw createTypeMismatchError(
                type: String.self,
                for: state.pointee.buildCodingPath(appending: additionalKey),
                value: value
            )
        }
        return string
    }

    @inline(__always)
    func unboxDouble<K: CodingKey>(from value: JSON, additionalKey: K? = nil) throws -> Double {
        try checkNotNull(value, expectedType: Double.self, additionalKey: additionalKey)
        return try unboxFloatingPoint(from: value, as: Double.self, additionalKey: additionalKey)
    }

    @inline(__always)
    func unboxFloatingPoint<F: BinaryFloatingPoint & LosslessStringConvertible>(
        from value: JSON,
        as type: F.Type,
        additionalKey: (some CodingKey)? = nil
    ) throws -> F {
        if yyjson_is_real(value.pointer) {
            let v = unsafe_yyjson_get_real(value.pointer)
            if _fastPath(v.isFinite || state.pointee.json5) {
                return F(v)
            }
            throw throwNonFiniteError(value)
        }
        if yyjson_is_sint(value.pointer) {
            return F(unsafe_yyjson_get_sint(value.pointer))
        }
        if yyjson_is_uint(value.pointer) {
            return F(unsafe_yyjson_get_uint(value.pointer))
        }
        return try unboxFloatingPointSlow(from: value, as: type, additionalKey: additionalKey, additionalIndex: nil, elementIndex: nil)
    }

    @inline(__always)
    func unboxFloatingPointWithIndex<F: BinaryFloatingPoint & LosslessStringConvertible>(
        from value: JSON,
        as type: F.Type,
        index: Int
    ) throws -> F {
        if yyjson_is_real(value.pointer) {
            let v = unsafe_yyjson_get_real(value.pointer)
            if _fastPath(v.isFinite || state.pointee.json5) {
                return F(v)
            }
            throw throwNonFiniteError(value)
        }
        if yyjson_is_sint(value.pointer) {
            return F(unsafe_yyjson_get_sint(value.pointer))
        }
        if yyjson_is_uint(value.pointer) {
            return F(unsafe_yyjson_get_uint(value.pointer))
        }
        return try unboxFloatingPointSlow(from: value, as: type, additionalKey: _CodingKey?.none, additionalIndex: index, elementIndex: nil)
    }
}

// MARK: - SingleValueDecodingContainer

extension _JSONDecoder: SingleValueDecodingContainer {
    @inline(__always)
    func decodeNil() -> Bool {
        return yyjson_is_null(valuePtr)
    }

    @inline(__always)
    func decode(_: Bool.Type) throws -> Bool {
        guard yyjson_is_bool(valuePtr) else {
            throw createTypeMismatchError(type: Bool.self, for: codingPath, value: topValue)
        }
        return unsafe_yyjson_get_bool(valuePtr)
    }

    @inline(__always)
    func decode(_: String.Type) throws -> String {
        guard let string = state.pointee.json5 ? topValue.stringWhenJSON5 : topValue.string else {
            throw createTypeMismatchError(type: String.self, for: codingPath, value: topValue)
        }
        return string
    }

    @inline(__always)
    func decode(_: Double.Type) throws -> Double {
        try unboxFloatingPoint(from: topValue, as: Double.self, additionalKey: _CodingKey?.none)
    }

    @inline(__always)
    func decode(_: Float.Type) throws -> Float {
        try unboxFloatingPoint(from: topValue, as: Float.self, additionalKey: _CodingKey?.none)
    }

    @inline(__always) func decode(_: Int.Type) throws -> Int { try decodeInteger() }
    @inline(__always) func decode(_: Int8.Type) throws -> Int8 { try decodeInteger() }
    @inline(__always) func decode(_: Int16.Type) throws -> Int16 { try decodeInteger() }
    @inline(__always) func decode(_: Int32.Type) throws -> Int32 { try decodeInteger() }
    @inline(__always) func decode(_: Int64.Type) throws -> Int64 { try decodeInteger() }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, macCatalyst 18.0, visionOS 2.0, *)
    @inline(__always) func decode(_: Int128.Type) throws -> Int128 { try decodeInteger() }

    @inline(__always) func decode(_: UInt.Type) throws -> UInt { try decodeInteger() }
    @inline(__always) func decode(_: UInt8.Type) throws -> UInt8 { try decodeInteger() }
    @inline(__always) func decode(_: UInt16.Type) throws -> UInt16 { try decodeInteger() }
    @inline(__always) func decode(_: UInt32.Type) throws -> UInt32 { try decodeInteger() }
    @inline(__always) func decode(_: UInt64.Type) throws -> UInt64 { try decodeInteger() }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, macCatalyst 18.0, visionOS 2.0, *)
    @inline(__always) func decode(_: UInt128.Type) throws -> UInt128 { try decodeInteger() }

    @inline(__always)
    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        return try unbox(topValue, as: type, additionalKey: _CodingKey?.none)
    }

    @inline(__always)
    private func decodeInteger<T: FixedWidthInteger>() throws -> T {
        if let int: T = topValue.integer() {
            return int
        }
        throw throwSingleValueIntegerError(T.self)
    }

    @inline(never)
    private func throwSingleValueIntegerError<T: FixedWidthInteger>(_ type: T.Type) -> DecodingError {
        guard topValue.isNumber else {
            return createTypeMismatchError(type: T.self, for: codingPath, value: topValue)
        }
        return DecodingError.dataCorrupted(.init(
            codingPath: codingPath,
            debugDescription: "Number \(topValue.numberValue) is not representable in Swift."
        ))
    }
}

// MARK: - DefaultKeyedDecodingContainer (24-byte struct, zero class allocation, sequential yyjson iterator)

private struct DefaultKeyedDecodingContainer<K: CodingKey>: KeyedDecodingContainerProtocol {
    typealias Key = K

    let state: UnsafeMutablePointer<_DecoderState>
    let objectPtr: UnsafeMutablePointer<yyjson_val>?
    let iterPtr: UnsafeMutablePointer<yyjson_obj_iter>?

    var codingPath: [CodingKey] {
        state.pointee.buildCodingPath()
    }

    var allKeys: [K] {
        var result: [K] = []
        var iter = yyjson_obj_iter()
        guard yyjson_obj_iter_init(objectPtr, &iter) else { return result }
        let objSize = Int(yyjson_obj_size(objectPtr))
        if objSize == 0 { return result }
        result.reserveCapacity(objSize)
        if objSize == 1 {
            if let keyPtr = yyjson_obj_iter_next(&iter), let keyCStr = yyjson_get_str(keyPtr) {
                let len = yyjson_get_len(keyPtr)
                let keyStr = String(
                    decoding: UnsafeBufferPointer(
                        start: UnsafeRawPointer(keyCStr).assumingMemoryBound(to: UInt8.self),
                        count: len
                    ),
                    as: UTF8.self
                )
                if let k = K(stringValue: keyStr) {
                    result.append(k)
                }
            }
            return result
        }
        var bloom: UInt64 = 0
        var seen: Set<String>? = nil
        while let keyPtr = yyjson_obj_iter_next(&iter) {
            if let keyCStr = yyjson_get_str(keyPtr) {
                let len = yyjson_get_len(keyPtr)
                let rawBytes = UnsafeRawPointer(keyCStr).assumingMemoryBound(to: UInt8.self)
                let keyStr = String(
                    decoding: UnsafeBufferPointer(start: rawBytes, count: len),
                    as: UTF8.self
                )
                if seen != nil {
                    if seen!.insert(keyStr).inserted, let k = K(stringValue: keyStr) {
                        result.append(k)
                    }
                } else {
                    var h: UInt64 = 0xcbf29ce484222325
                    var i = 0
                    while i < len {
                        h = (h ^ UInt64(rawBytes[i])) &* 0x100000001b3
                        i &+= 1
                    }
                    let mask: UInt64 = (1 &<< (h & 63)) | (1 &<< ((h &>> 6) & 63))
                    if (bloom & mask) == mask {
                        var dup = false
                        for existing in result where existing.stringValue == keyStr {
                            dup = true
                            break
                        }
                        if dup { continue }
                        if result.count >= 16 {
                            var s = Set<String>(minimumCapacity: objSize)
                            for existing in result { s.insert(existing.stringValue) }
                            s.insert(keyStr)
                            seen = s
                        }
                    } else {
                        bloom |= mask
                    }
                    if let k = K(stringValue: keyStr) {
                        result.append(k)
                    }
                }
            }
        }
        return result
    }

    @inline(__always)
    func contains(_ key: K) -> Bool {
        var str = key.stringValue
        return str.withUTF8 { buf in
            if let base = buf.baseAddress {
                return yyjson_obj_getn(objectPtr, base, buf.count) != nil
            }
            return yyjson_obj_getn(objectPtr, "", 0) != nil
        }
    }

    @inline(__always)
    func decodeNil(forKey key: K) throws -> Bool {
        var str = key.stringValue
        guard let valPtr = str.withUTF8({ buf -> UnsafeMutablePointer<yyjson_val>? in
            if let base = buf.baseAddress {
                return yyjson_obj_getn(objectPtr, base, buf.count)
            }
            return yyjson_obj_getn(objectPtr, "", 0)
        }) else {
            throw throwKeyNotFound(key)
        }
        return yyjson_is_null(valPtr)
    }

    @inline(__always)
    func decode(_ type: Bool.Type, forKey key: K) throws -> Bool {
        let valPtr = try getValuePtr(forKey: key)
        guard yyjson_is_bool(valPtr) else {
            throw createTypeMismatchError(type: Bool.self, forKey: key, value: JSON(pointer: valPtr))
        }
        return unsafe_yyjson_get_bool(valPtr)
    }

    @inline(__always)
    func decodeIfPresent(_ type: Bool.Type, forKey key: K) throws -> Bool? {
        guard let valPtr = getValuePtrIfPresent(forKey: key), !yyjson_is_null(valPtr) else {
            return nil
        }
        guard yyjson_is_bool(valPtr) else {
            throw createTypeMismatchError(type: Bool.self, forKey: key, value: JSON(pointer: valPtr))
        }
        return unsafe_yyjson_get_bool(valPtr)
    }

    @inline(__always)
    func decode(_ type: String.Type, forKey key: K) throws -> String {
        let valPtr = try getValuePtr(forKey: key)
        let jsonValue = JSON(pointer: valPtr)
        guard let string = state.pointee.json5 ? jsonValue.stringWhenJSON5 : jsonValue.string else {
            throw createTypeMismatchError(type: String.self, forKey: key, value: jsonValue)
        }
        return string
    }

    @inline(__always)
    func decodeIfPresent(_ type: String.Type, forKey key: K) throws -> String? {
        guard let valPtr = getValuePtrIfPresent(forKey: key), !yyjson_is_null(valPtr) else {
            return nil
        }
        let jsonValue = JSON(pointer: valPtr)
        guard let string = state.pointee.json5 ? jsonValue.stringWhenJSON5 : jsonValue.string else {
            throw createTypeMismatchError(type: String.self, forKey: key, value: jsonValue)
        }
        return string
    }

    @inline(__always)
    func decode(_: Double.Type, forKey key: K) throws -> Double {
        let valPtr = try getValuePtr(forKey: key)
        return try _JSONDecoder(state: state, valuePtr: objectPtr)
            .unboxFloatingPoint(from: JSON(pointer: valPtr), as: Double.self, additionalKey: key)
    }

    @inline(__always)
    func decodeIfPresent(_: Double.Type, forKey key: K) throws -> Double? {
        guard let valPtr = getValuePtrIfPresent(forKey: key), !yyjson_is_null(valPtr) else {
            return nil
        }
        return try _JSONDecoder(state: state, valuePtr: objectPtr)
            .unboxFloatingPoint(from: JSON(pointer: valPtr), as: Double.self, additionalKey: key)
    }

    @inline(__always)
    func decode(_: Float.Type, forKey key: K) throws -> Float {
        let valPtr = try getValuePtr(forKey: key)
        return try _JSONDecoder(state: state, valuePtr: objectPtr)
            .unboxFloatingPoint(from: JSON(pointer: valPtr), as: Float.self, additionalKey: key)
    }

    @inline(__always)
    func decodeIfPresent(_ type: Float.Type, forKey key: K) throws -> Float? {
        guard let valPtr = getValuePtrIfPresent(forKey: key), !yyjson_is_null(valPtr) else {
            return nil
        }
        return try _JSONDecoder(state: state, valuePtr: objectPtr)
            .unboxFloatingPoint(from: JSON(pointer: valPtr), as: Float.self, additionalKey: key)
    }

    @inline(__always) func decode(_: Int.Type, forKey key: K) throws -> Int { try decodeInteger(try getValuePtr(forKey: key), forKey: key) }
    @inline(__always) func decodeIfPresent(_: Int.Type, forKey key: K) throws -> Int? {
        guard let valPtr = getValuePtrIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(valPtr, forKey: key)
    }
    @inline(__always) func decode(_: Int8.Type, forKey key: K) throws -> Int8 { try decodeInteger(try getValuePtr(forKey: key), forKey: key) }
    @inline(__always) func decodeIfPresent(_: Int8.Type, forKey key: K) throws -> Int8? {
        guard let valPtr = getValuePtrIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(valPtr, forKey: key)
    }
    @inline(__always) func decode(_: Int16.Type, forKey key: K) throws -> Int16 { try decodeInteger(try getValuePtr(forKey: key), forKey: key) }
    @inline(__always) func decodeIfPresent(_: Int16.Type, forKey key: K) throws -> Int16? {
        guard let valPtr = getValuePtrIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(valPtr, forKey: key)
    }
    @inline(__always) func decode(_: Int32.Type, forKey key: K) throws -> Int32 { try decodeInteger(try getValuePtr(forKey: key), forKey: key) }
    @inline(__always) func decodeIfPresent(_: Int32.Type, forKey key: K) throws -> Int32? {
        guard let valPtr = getValuePtrIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(valPtr, forKey: key)
    }
    @inline(__always) func decode(_: Int64.Type, forKey key: K) throws -> Int64 { try decodeInteger(try getValuePtr(forKey: key), forKey: key) }
    @inline(__always) func decodeIfPresent(_: Int64.Type, forKey key: K) throws -> Int64? {
        guard let valPtr = getValuePtrIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(valPtr, forKey: key)
    }
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, macCatalyst 18.0, visionOS 2.0, *)
    @inline(__always) func decode(_: Int128.Type, forKey key: K) throws -> Int128 { try decodeInteger(try getValuePtr(forKey: key), forKey: key) }

    @inline(__always) func decode(_: UInt.Type, forKey key: K) throws -> UInt { try decodeInteger(try getValuePtr(forKey: key), forKey: key) }
    @inline(__always) func decodeIfPresent(_: UInt.Type, forKey key: K) throws -> UInt? {
        guard let valPtr = getValuePtrIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(valPtr, forKey: key)
    }
    @inline(__always) func decode(_: UInt8.Type, forKey key: K) throws -> UInt8 { try decodeInteger(try getValuePtr(forKey: key), forKey: key) }
    @inline(__always) func decodeIfPresent(_: UInt8.Type, forKey key: K) throws -> UInt8? {
        guard let valPtr = getValuePtrIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(valPtr, forKey: key)
    }
    @inline(__always) func decode(_: UInt16.Type, forKey key: K) throws -> UInt16 { try decodeInteger(try getValuePtr(forKey: key), forKey: key) }
    @inline(__always) func decodeIfPresent(_: UInt16.Type, forKey key: K) throws -> UInt16? {
        guard let valPtr = getValuePtrIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(valPtr, forKey: key)
    }
    @inline(__always) func decode(_: UInt32.Type, forKey key: K) throws -> UInt32 { try decodeInteger(try getValuePtr(forKey: key), forKey: key) }
    @inline(__always) func decodeIfPresent(_: UInt32.Type, forKey key: K) throws -> UInt32? {
        guard let valPtr = getValuePtrIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(valPtr, forKey: key)
    }
    @inline(__always) func decode(_: UInt64.Type, forKey key: K) throws -> UInt64 { try decodeInteger(try getValuePtr(forKey: key), forKey: key) }
    @inline(__always) func decodeIfPresent(_: UInt64.Type, forKey key: K) throws -> UInt64? {
        guard let valPtr = getValuePtrIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(valPtr, forKey: key)
    }
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, macCatalyst 18.0, visionOS 2.0, *)
    @inline(__always) func decode(_: UInt128.Type, forKey key: K) throws -> UInt128 { try decodeInteger(try getValuePtr(forKey: key), forKey: key) }

    @inline(__always)
    func decode<T: Decodable>(_ type: T.Type, forKey key: K) throws -> T {
        let valPtr = try getValuePtr(forKey: key)
        return try _JSONDecoder(state: state, valuePtr: objectPtr)
            .unbox(JSON(pointer: valPtr), as: type, additionalKey: key)
    }

    @inline(__always)
    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: K) throws -> T? {
        guard let valPtr = getValuePtrIfPresent(forKey: key), !yyjson_is_null(valPtr) else {
            return nil
        }
        return try _JSONDecoder(state: state, valuePtr: objectPtr)
            .unbox(JSON(pointer: valPtr), as: type, additionalKey: key)
    }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: K) throws -> KeyedDecodingContainer<NestedKey> {
        let valPtr = try getValuePtr(forKey: key)
        state.pointee.pushKey(key)
        defer { state.pointee.popPath() }
        return try _JSONDecoder(state: state, valuePtr: valPtr).container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: K) throws -> UnkeyedDecodingContainer {
        let valPtr = try getValuePtr(forKey: key)
        state.pointee.pushKey(key)
        defer { state.pointee.popPath() }
        return try _JSONDecoder(state: state, valuePtr: valPtr).unkeyedContainer()
    }

    func superDecoder() throws -> Decoder {
        return decoderForKeyNoThrow(_CodingKey.super)
    }

    func superDecoder(forKey key: K) throws -> Decoder {
        return decoderForKeyNoThrow(key)
    }

    @inline(never)
    private func decoderForKeyNoThrow(_ key: some CodingKey) -> Decoder {
        let valPtr = getValuePtrIfPresent(forKey: key)
        let basePath = state.pointee.buildCodingPath(appending: key)
        let detached = _DetachedDecoderState(
            options: state.pointee.options,
            canReparseRaw: state.pointee.canReparseRaw,
            basePath: basePath
        )
        return _SuperJSONDecoder(storage: detached, valuePtr: valPtr)
    }

    @inline(__always)
    private func getValuePtr(forKey key: some CodingKey) throws -> UnsafeMutablePointer<yyjson_val> {
        var str = key.stringValue
        let valPtr: UnsafeMutablePointer<yyjson_val>? = str.withUTF8 { buf in
            if let base = buf.baseAddress {
                if let iterPtr {
                    return yyjson_obj_iter_getn(iterPtr, base, buf.count)
                }
                return yyjson_obj_getn(objectPtr, base, buf.count)
            }
            if let iterPtr {
                return yyjson_obj_iter_getn(iterPtr, "", 0)
            }
            return yyjson_obj_getn(objectPtr, "", 0)
        }
        guard let valPtr else {
            throw throwKeyNotFound(key)
        }
        return valPtr
    }

    @inline(__always)
    private func getValuePtrIfPresent(forKey key: some CodingKey) -> UnsafeMutablePointer<yyjson_val>? {
        var str = key.stringValue
        return str.withUTF8 { buf in
            if let base = buf.baseAddress {
                if let iterPtr {
                    return yyjson_obj_iter_getn(iterPtr, base, buf.count)
                }
                return yyjson_obj_getn(objectPtr, base, buf.count)
            }
            if let iterPtr {
                return yyjson_obj_iter_getn(iterPtr, "", 0)
            }
            return yyjson_obj_getn(objectPtr, "", 0)
        }
    }

    @inline(never)
    private func throwKeyNotFound(_ key: some CodingKey) -> DecodingError {
        DecodingError.keyNotFound(key, .init(
            codingPath: codingPath,
            debugDescription: "No value associated with key \(key) (\"\(key.stringValue)\")."
        ))
    }

    @inline(never)
    private func createTypeMismatchError(type: Any.Type, forKey key: K, value: JSON) -> DecodingError {
        DecodingError.typeMismatch(type, .init(
            codingPath: state.pointee.buildCodingPath(appending: key),
            debugDescription: "Expected to decode \(type) but found \(value.debugDataTypeDescription) instead."
        ))
    }

    @inline(__always)
    private func decodeInteger<T: FixedWidthInteger>(_ valPtr: UnsafeMutablePointer<yyjson_val>, forKey key: K) throws -> T {
        let jsonValue = JSON(pointer: valPtr)
        if let int: T = jsonValue.integer() {
            return int
        }
        throw throwIntegerError(jsonValue, expectedType: T.self, forKey: key)
    }

    @inline(__always)
    private func decodeIntegerIfPresent<T: FixedWidthInteger>(_ valPtr: UnsafeMutablePointer<yyjson_val>, forKey key: K) throws -> T? {
        if yyjson_is_null(valPtr) { return nil }
        let jsonValue = JSON(pointer: valPtr)
        if let int: T = jsonValue.integer() {
            return int
        }
        throw throwIntegerError(jsonValue, expectedType: T.self, forKey: key)
    }

    @inline(never)
    private func throwIntegerError<T: FixedWidthInteger>(_ jsonValue: JSON, expectedType: T.Type, forKey key: K) -> DecodingError {
        guard jsonValue.isNumber else {
            return createTypeMismatchError(type: T.self, forKey: key, value: jsonValue)
        }
        return DecodingError.dataCorrupted(.init(
            codingPath: codingPath,
            debugDescription: "Number \(jsonValue.numberValue) is not representable in Swift."
        ))
    }
}

// MARK: - PreTransformKeyedDecodingContainer (for convertFromSnakeCase / custom key strategies)

private struct PreTransformKeyedDecodingContainer<K: CodingKey>: KeyedDecodingContainerProtocol {
    typealias Key = K

    let state: UnsafeMutablePointer<_DecoderState>
    let objectPtr: UnsafeMutablePointer<yyjson_val>?
    let keyValues: [String: JSON]

    init(state: UnsafeMutablePointer<_DecoderState>, objectPtr: UnsafeMutablePointer<yyjson_val>?) throws {
        self.state = state
        self.objectPtr = objectPtr
        self.keyValues = Self.buildKeyValues(
            from: objectPtr,
            state: state,
            keyDecodingStrategy: state.pointee.options.keyDecodingStrategy
        )
    }

    static func buildKeyValues(
        from valuePointer: UnsafeMutablePointer<yyjson_val>?,
        state: UnsafeMutablePointer<_DecoderState>,
        keyDecodingStrategy: JSONDecoder.KeyDecodingStrategy
    ) -> [String: JSON] {
        var result: [String: JSON] = [:]
        var iter = yyjson_obj_iter()
        guard yyjson_obj_iter_init(valuePointer, &iter) else {
            return [:]
        }
        result.reserveCapacity(Int(yyjson_obj_size(valuePointer)))

        switch keyDecodingStrategy {
        case .convertFromSnakeCase:
            while let keyPtr = yyjson_obj_iter_next(&iter) {
                if let keyCString = yyjson_get_str(keyPtr), let valuePtr = yyjson_obj_iter_get_val(keyPtr) {
                    let len = yyjson_get_len(keyPtr)
                    let jsonKey = String(
                        decoding: UnsafeBufferPointer(
                            start: UnsafeRawPointer(keyCString).assumingMemoryBound(to: UInt8.self),
                            count: len
                        ),
                        as: UTF8.self
                    )
                    result[SnakeCaseKeyConverter.convertFromSnakeCase(jsonKey)]._setIfNil(to: JSON(pointer: valuePtr))
                }
            }
        case .custom(let converter):
            let codingPathForCustomConverter = state.pointee.buildCodingPath()
            while let keyPtr = yyjson_obj_iter_next(&iter) {
                if let keyCString = yyjson_get_str(keyPtr), let valuePtr = yyjson_obj_iter_get_val(keyPtr) {
                    let len = yyjson_get_len(keyPtr)
                    let jsonKey = String(
                        decoding: UnsafeBufferPointer(
                            start: UnsafeRawPointer(keyCString).assumingMemoryBound(to: UInt8.self),
                            count: len
                        ),
                        as: UTF8.self
                    )
                    var pathForKey = codingPathForCustomConverter
                    pathForKey.append(_CodingKey(stringValue: jsonKey)!)
                    result[converter(pathForKey).stringValue]._setIfNil(to: JSON(pointer: valuePtr))
                }
            }
        default:
            while let keyPtr = yyjson_obj_iter_next(&iter) {
                if let keyCString = yyjson_get_str(keyPtr), let valuePtr = yyjson_obj_iter_get_val(keyPtr) {
                    let len = yyjson_get_len(keyPtr)
                    let jsonKey = String(
                        decoding: UnsafeBufferPointer(
                            start: UnsafeRawPointer(keyCString).assumingMemoryBound(to: UInt8.self),
                            count: len
                        ),
                        as: UTF8.self
                    )
                    result[jsonKey]._setIfNil(to: JSON(pointer: valuePtr))
                }
            }
        }
        return result
    }

    var codingPath: [CodingKey] { state.pointee.buildCodingPath() }
    var allKeys: [K] { keyValues.keys.compactMap { K(stringValue: $0) } }
    func contains(_ key: K) -> Bool { keyValues[key.stringValue] != nil }
    func decodeNil(forKey key: K) throws -> Bool { try getValue(forKey: key).isNull }

    func decode(_ type: Bool.Type, forKey key: K) throws -> Bool {
        let jsonValue = try getValue(forKey: key)
        guard let bool = jsonValue.bool else {
            throw createTypeMismatchError(type: Bool.self, forKey: key, value: jsonValue)
        }
        return bool
    }

    func decodeIfPresent(_ type: Bool.Type, forKey key: K) throws -> Bool? {
        guard let jsonValue = getValueIfPresent(forKey: key), !jsonValue.isNull else { return nil }
        guard let bool = jsonValue.bool else {
            throw createTypeMismatchError(type: Bool.self, forKey: key, value: jsonValue)
        }
        return bool
    }

    func decode(_ type: String.Type, forKey key: K) throws -> String {
        let jsonValue = try getValue(forKey: key)
        guard let string = state.pointee.json5 ? jsonValue.stringWhenJSON5 : jsonValue.string else {
            throw createTypeMismatchError(type: String.self, forKey: key, value: jsonValue)
        }
        return string
    }

    func decodeIfPresent(_ type: String.Type, forKey key: K) throws -> String? {
        guard let jsonValue = getValueIfPresent(forKey: key), !jsonValue.isNull else { return nil }
        guard let string = state.pointee.json5 ? jsonValue.stringWhenJSON5 : jsonValue.string else {
            throw createTypeMismatchError(type: String.self, forKey: key, value: jsonValue)
        }
        return string
    }

    func decode(_: Double.Type, forKey key: K) throws -> Double {
        try _JSONDecoder(state: state, valuePtr: objectPtr)
            .unboxFloatingPoint(from: try getValue(forKey: key), as: Double.self, additionalKey: key)
    }

    func decodeIfPresent(_: Double.Type, forKey key: K) throws -> Double? {
        guard let jsonValue = getValueIfPresent(forKey: key), !jsonValue.isNull else { return nil }
        return try _JSONDecoder(state: state, valuePtr: objectPtr)
            .unboxFloatingPoint(from: jsonValue, as: Double.self, additionalKey: key)
    }

    func decode(_: Float.Type, forKey key: K) throws -> Float {
        try _JSONDecoder(state: state, valuePtr: objectPtr)
            .unboxFloatingPoint(from: try getValue(forKey: key), as: Float.self, additionalKey: key)
    }

    func decodeIfPresent(_ type: Float.Type, forKey key: K) throws -> Float? {
        guard let jsonValue = getValueIfPresent(forKey: key), !jsonValue.isNull else { return nil }
        return try _JSONDecoder(state: state, valuePtr: objectPtr)
            .unboxFloatingPoint(from: jsonValue, as: Float.self, additionalKey: key)
    }

    func decode(_: Int.Type, forKey key: K) throws -> Int { try decodeInteger(try getValue(forKey: key), forKey: key) }
    func decodeIfPresent(_: Int.Type, forKey key: K) throws -> Int? {
        guard let jsonValue = getValueIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(jsonValue, forKey: key)
    }
    func decode(_: Int8.Type, forKey key: K) throws -> Int8 { try decodeInteger(try getValue(forKey: key), forKey: key) }
    func decodeIfPresent(_: Int8.Type, forKey key: K) throws -> Int8? {
        guard let jsonValue = getValueIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(jsonValue, forKey: key)
    }
    func decode(_: Int16.Type, forKey key: K) throws -> Int16 { try decodeInteger(try getValue(forKey: key), forKey: key) }
    func decodeIfPresent(_: Int16.Type, forKey key: K) throws -> Int16? {
        guard let jsonValue = getValueIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(jsonValue, forKey: key)
    }
    func decode(_: Int32.Type, forKey key: K) throws -> Int32 { try decodeInteger(try getValue(forKey: key), forKey: key) }
    func decodeIfPresent(_: Int32.Type, forKey key: K) throws -> Int32? {
        guard let jsonValue = getValueIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(jsonValue, forKey: key)
    }
    func decode(_: Int64.Type, forKey key: K) throws -> Int64 { try decodeInteger(try getValue(forKey: key), forKey: key) }
    func decodeIfPresent(_: Int64.Type, forKey key: K) throws -> Int64? {
        guard let jsonValue = getValueIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(jsonValue, forKey: key)
    }
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, macCatalyst 18.0, visionOS 2.0, *)
    func decode(_: Int128.Type, forKey key: K) throws -> Int128 { try decodeInteger(try getValue(forKey: key), forKey: key) }

    func decode(_: UInt.Type, forKey key: K) throws -> UInt { try decodeInteger(try getValue(forKey: key), forKey: key) }
    func decodeIfPresent(_: UInt.Type, forKey key: K) throws -> UInt? {
        guard let jsonValue = getValueIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(jsonValue, forKey: key)
    }
    func decode(_: UInt8.Type, forKey key: K) throws -> UInt8 { try decodeInteger(try getValue(forKey: key), forKey: key) }
    func decodeIfPresent(_: UInt8.Type, forKey key: K) throws -> UInt8? {
        guard let jsonValue = getValueIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(jsonValue, forKey: key)
    }
    func decode(_: UInt16.Type, forKey key: K) throws -> UInt16 { try decodeInteger(try getValue(forKey: key), forKey: key) }
    func decodeIfPresent(_: UInt16.Type, forKey key: K) throws -> UInt16? {
        guard let jsonValue = getValueIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(jsonValue, forKey: key)
    }
    func decode(_: UInt32.Type, forKey key: K) throws -> UInt32 { try decodeInteger(try getValue(forKey: key), forKey: key) }
    func decodeIfPresent(_: UInt32.Type, forKey key: K) throws -> UInt32? {
        guard let jsonValue = getValueIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(jsonValue, forKey: key)
    }
    func decode(_: UInt64.Type, forKey key: K) throws -> UInt64 { try decodeInteger(try getValue(forKey: key), forKey: key) }
    func decodeIfPresent(_: UInt64.Type, forKey key: K) throws -> UInt64? {
        guard let jsonValue = getValueIfPresent(forKey: key) else { return nil }
        return try decodeIntegerIfPresent(jsonValue, forKey: key)
    }
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, macCatalyst 18.0, visionOS 2.0, *)
    func decode(_: UInt128.Type, forKey key: K) throws -> UInt128 { try decodeInteger(try getValue(forKey: key), forKey: key) }

    func decode<T: Decodable>(_ type: T.Type, forKey key: K) throws -> T {
        try _JSONDecoder(state: state, valuePtr: objectPtr)
            .unbox(try getValue(forKey: key), as: type, additionalKey: key)
    }

    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: K) throws -> T? {
        guard let jsonValue = getValueIfPresent(forKey: key), !jsonValue.isNull else { return nil }
        return try _JSONDecoder(state: state, valuePtr: objectPtr)
            .unbox(jsonValue, as: type, additionalKey: key)
    }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: K) throws -> KeyedDecodingContainer<NestedKey> {
        let value = try getValue(forKey: key)
        state.pointee.pushKey(key)
        defer { state.pointee.popPath() }
        return try _JSONDecoder(state: state, valuePtr: value.pointer).container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: K) throws -> UnkeyedDecodingContainer {
        let value = try getValue(forKey: key)
        state.pointee.pushKey(key)
        defer { state.pointee.popPath() }
        return try _JSONDecoder(state: state, valuePtr: value.pointer).unkeyedContainer()
    }

    func superDecoder() throws -> Decoder { decoderForKeyNoThrow(_CodingKey.super) }
    func superDecoder(forKey key: K) throws -> Decoder { decoderForKeyNoThrow(key) }

    private func decoderForKeyNoThrow(_ key: some CodingKey) -> Decoder {
        let valPtr = getValueIfPresent(forKey: key)?.pointer
        let basePath = state.pointee.buildCodingPath(appending: key)
        let detached = _DetachedDecoderState(
            options: state.pointee.options,
            canReparseRaw: state.pointee.canReparseRaw,
            basePath: basePath
        )
        return _SuperJSONDecoder(storage: detached, valuePtr: valPtr)
    }

    @inline(__always)
    private func getValue(forKey key: some CodingKey) throws -> JSON {
        guard let value = keyValues[key.stringValue] else {
            throw DecodingError.keyNotFound(key, .init(
                codingPath: codingPath,
                debugDescription: "No value associated with key \(key) (\"\(key.stringValue)\")."
            ))
        }
        return value
    }

    @inline(__always)
    private func getValueIfPresent(forKey key: some CodingKey) -> JSON? {
        keyValues[key.stringValue]
    }

    private func createTypeMismatchError(type: Any.Type, forKey key: K, value: JSON) -> DecodingError {
        DecodingError.typeMismatch(type, .init(
            codingPath: state.pointee.buildCodingPath(appending: key),
            debugDescription: "Expected to decode \(type) but found \(value.debugDataTypeDescription) instead."
        ))
    }

    @inline(__always)
    private func decodeInteger<T: FixedWidthInteger>(_ jsonValue: JSON, forKey key: K) throws -> T {
        guard let int: T = jsonValue.integer() else {
            guard jsonValue.isNumber else {
                throw createTypeMismatchError(type: T.self, forKey: key, value: jsonValue)
            }
            throw DecodingError.dataCorrupted(.init(
                codingPath: codingPath,
                debugDescription: "Number \(jsonValue.numberValue) is not representable in Swift."
            ))
        }
        return int
    }

    @inline(__always)
    private func decodeIntegerIfPresent<T: FixedWidthInteger>(_ jsonValue: JSON, forKey key: K) throws -> T? {
        if jsonValue.isNull { return nil }
        return try decodeInteger(jsonValue, forKey: key)
    }
}

// MARK: - JSONUnkeyedDecodingContainer (24 bytes: fits inline in `any UnkeyedDecodingContainer` existential!)

private struct JSONUnkeyedDecodingContainer: UnkeyedDecodingContainer {
    let state: UnsafeMutablePointer<_DecoderState>
    private var cur: UnsafeMutablePointer<yyjson_val>?
    // High 32 bits: count, Low 32 bits: currentIndex
    private var packed: UInt64

    @inline(__always)
    init(state: UnsafeMutablePointer<_DecoderState>, arrayPtr: UnsafeMutablePointer<yyjson_val>?) {
        self.state = state
        let c = UInt64(yyjson_arr_size(arrayPtr))
        self.cur = c > 0 ? yyjson_arr_get_first(arrayPtr) : nil
        self.packed = c << 32
    }

    @inline(__always)
    var count: Int? { Int(packed >> 32) }

    @inline(__always)
    var currentIndex: Int { Int(packed & 0xFFFF_FFFF) }

    @inline(__always)
    var isAtEnd: Bool { (packed & 0xFFFF_FFFF) >= (packed >> 32) }

    var codingPath: [CodingKey] { state.pointee.buildCodingPath() }

    @inline(__always)
    private var currentCodingPath: [CodingKey] {
        state.pointee.buildCodingPath(appendingIndex: currentIndex)
    }

    @inline(__always)
    private func currentValue<T>(ofType type: T.Type) throws -> UnsafeMutablePointer<yyjson_val>? {
        if _fastPath(!isAtEnd) {
            return cur
        }
        throw throwAtEnd(ofType: type)
    }

    @inline(never)
    private func throwAtEnd<T>(ofType type: T.Type) -> DecodingError {
        DecodingError.valueNotFound(
            type,
            .init(
                codingPath: currentCodingPath,
                debugDescription: "Cannot get next value -- unkeyed container is at end.",
                underlyingError: nil
            )
        )
    }

    @inline(__always)
    private mutating func advance() {
        packed &+= 1
        if (packed & 0xFFFF_FFFF) < (packed >> 32) {
            cur = unsafe_yyjson_get_next(cur)
        } else {
            cur = nil
        }
    }

    @inline(__always)
    mutating func decodeNil() throws -> Bool {
        let ptr = try currentValue(ofType: Never.self)
        if yyjson_is_null(ptr) {
            advance()
            return true
        }
        return false
    }

    @inline(__always)
    mutating func decode(_ type: Bool.Type) throws -> Bool {
        let ptr = try currentValue(ofType: Bool.self)
        guard yyjson_is_bool(ptr) else {
            throw _JSONDecoder(state: state, valuePtr: ptr).createTypeMismatchError(type: type, for: codingPath, value: JSON(pointer: ptr))
        }
        advance()
        return unsafe_yyjson_get_bool(ptr)
    }

    @inline(__always)
    mutating func decode(_ type: String.Type) throws -> String {
        let ptr = try currentValue(ofType: String.self)
        let val = JSON(pointer: ptr)
        guard let string = state.pointee.json5 ? val.stringWhenJSON5 : val.string else {
            throw _JSONDecoder(state: state, valuePtr: ptr).createTypeMismatchError(type: type, for: currentCodingPath, value: val)
        }
        advance()
        return string
    }

    @inline(__always)
    mutating func decode(_: Double.Type) throws -> Double {
        let ptr = try currentValue(ofType: Double.self)
        let result = try _JSONDecoder(state: state, valuePtr: ptr)
            .unboxFloatingPointWithIndex(from: JSON(pointer: ptr), as: Double.self, index: currentIndex)
        advance()
        return result
    }

    @inline(__always)
    mutating func decode(_: Float.Type) throws -> Float {
        let ptr = try currentValue(ofType: Float.self)
        let result = try _JSONDecoder(state: state, valuePtr: ptr)
            .unboxFloatingPointWithIndex(from: JSON(pointer: ptr), as: Float.self, index: currentIndex)
        advance()
        return result
    }

    @inline(__always) mutating func decode(_: Int.Type) throws -> Int { try decodeInteger(try currentValue(ofType: Int.self)) }
    @inline(__always) mutating func decode(_: Int8.Type) throws -> Int8 { try decodeInteger(try currentValue(ofType: Int8.self)) }
    @inline(__always) mutating func decode(_: Int16.Type) throws -> Int16 { try decodeInteger(try currentValue(ofType: Int16.self)) }
    @inline(__always) mutating func decode(_: Int32.Type) throws -> Int32 { try decodeInteger(try currentValue(ofType: Int32.self)) }
    @inline(__always) mutating func decode(_: Int64.Type) throws -> Int64 { try decodeInteger(try currentValue(ofType: Int64.self)) }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, macCatalyst 18.0, visionOS 2.0, *)
    @inline(__always) mutating func decode(_: Int128.Type) throws -> Int128 { try decodeInteger(try currentValue(ofType: Int128.self)) }

    @inline(__always) mutating func decode(_: UInt.Type) throws -> UInt { try decodeInteger(try currentValue(ofType: UInt.self)) }
    @inline(__always) mutating func decode(_: UInt8.Type) throws -> UInt8 { try decodeInteger(try currentValue(ofType: UInt8.self)) }
    @inline(__always) mutating func decode(_: UInt16.Type) throws -> UInt16 { try decodeInteger(try currentValue(ofType: UInt16.self)) }
    @inline(__always) mutating func decode(_: UInt32.Type) throws -> UInt32 { try decodeInteger(try currentValue(ofType: UInt32.self)) }
    @inline(__always) mutating func decode(_: UInt64.Type) throws -> UInt64 { try decodeInteger(try currentValue(ofType: UInt64.self)) }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, macCatalyst 18.0, visionOS 2.0, *)
    @inline(__always) mutating func decode(_: UInt128.Type) throws -> UInt128 { try decodeInteger(try currentValue(ofType: UInt128.self)) }

    @inline(__always)
    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let ptr = try currentValue(ofType: type)
        let result = try _JSONDecoder(state: state, valuePtr: ptr)
            .unboxWithIndex(JSON(pointer: ptr), as: type, index: currentIndex)
        advance()
        return result
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type) throws -> KeyedDecodingContainer<NestedKey> {
        let ptr = try currentValue(ofType: KeyedDecodingContainer<NestedKey>.self)
        state.pointee.pushIndex(currentIndex)
        defer { state.pointee.popPath() }
        let container = try _JSONDecoder(state: state, valuePtr: ptr).container(keyedBy: type)
        advance()
        return container
    }

    mutating func nestedUnkeyedContainer() throws -> UnkeyedDecodingContainer {
        let ptr = try currentValue(ofType: UnkeyedDecodingContainer.self)
        state.pointee.pushIndex(currentIndex)
        defer { state.pointee.popPath() }
        let container = try _JSONDecoder(state: state, valuePtr: ptr).unkeyedContainer()
        advance()
        return container
    }

    mutating func superDecoder() throws -> Decoder {
        let ptr = try currentValue(ofType: Decoder.self)
        let basePath = currentCodingPath
        let detached = _DetachedDecoderState(
            options: state.pointee.options,
            canReparseRaw: state.pointee.canReparseRaw,
            basePath: basePath
        )
        advance()
        return _SuperJSONDecoder(storage: detached, valuePtr: ptr)
    }

    @inline(__always)
    private mutating func decodeInteger<T: FixedWidthInteger>(_ ptr: UnsafeMutablePointer<yyjson_val>?) throws -> T {
        let jsonValue = JSON(pointer: ptr)
        guard let int: T = jsonValue.integer() else {
            throw throwIntegerError(jsonValue, expectedType: T.self)
        }
        advance()
        return int
    }

    @inline(never)
    private func throwIntegerError<T: FixedWidthInteger>(_ jsonValue: JSON, expectedType: T.Type) -> DecodingError {
        guard jsonValue.isNumber else {
            return _JSONDecoder(state: state, valuePtr: jsonValue.pointer)
                .createTypeMismatchError(type: T.self, for: currentCodingPath, value: jsonValue)
        }
        return DecodingError.dataCorrupted(.init(
            codingPath: codingPath,
            debugDescription: "Number \(jsonValue.numberValue) is not representable in Swift."
        ))
    }
}

// MARK: - Snake case key conversion

enum SnakeCaseKeyConverter {
    /// Same result as `convertFromSnakeCaseReference`, with a byte-level fast
    /// path for the common ASCII keys. Components that are not purely ASCII
    /// letters or purely digits use the reference, since `capitalized` has
    /// word-boundary rules of its own.
    static func convertFromSnakeCase(_ stringKey: String) -> String {
        var key = stringKey
        switch key.withUTF8(fastConvert) {
        case .unchanged: return stringKey
        case .converted(let result): return result
        case .unsupported: return convertFromSnakeCaseReference(stringKey)
        }
    }

    private enum FastResult {
        case unchanged
        case converted(String)
        case unsupported
    }

    private static let underscore = UInt8(ascii: "_")

    private static func fastConvert(_ bytes: UnsafeBufferPointer<UInt8>) -> FastResult {
        guard let first = bytes.firstIndex(where: { $0 != underscore }) else { return .unchanged }
        var last = bytes.count - 1
        while bytes[last] == underscore { last -= 1 }

        var componentCount = 0
        var index = first
        while index <= last {
            if bytes[index] == underscore {
                index += 1
                continue
            }
            componentCount += 1
            var hasLetter = false, hasDigit = false
            while index <= last && bytes[index] != underscore {
                let byte = bytes[index]
                if byte >= 0x80 { return .unsupported }
                if (byte | 0x20) >= UInt8(ascii: "a") && (byte | 0x20) <= UInt8(ascii: "z") {
                    hasLetter = true
                } else if byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") {
                    hasDigit = true
                } else {
                    return .unsupported
                }
                index += 1
            }
            if hasLetter && hasDigit { return .unsupported }
        }
        // A single component (no inner underscores) is left as is.
        if componentCount <= 1 { return .unchanged }

        let result = String(unsafeUninitializedCapacity: bytes.count) { out in
            var count = 0
            for i in 0..<first {
                out[count] = bytes[i]; count += 1
            }
            var isFirstComponent = true
            var index = first
            while index <= last {
                if bytes[index] == underscore {
                    index += 1
                    continue
                }
                var isComponentStart = true
                while index <= last && bytes[index] != underscore {
                    let byte = bytes[index]
                    let isLetter = byte > UInt8(ascii: "9")
                    if isLetter {
                        let uppercase = isComponentStart && !isFirstComponent
                        out[count] = uppercase ? byte & ~0x20 : byte | 0x20
                    } else {
                        out[count] = byte
                    }
                    count += 1
                    isComponentStart = false
                    index += 1
                }
                isFirstComponent = false
            }
            for i in (last + 1)..<bytes.count {
                out[count] = bytes[i]; count += 1
            }
            return count
        }
        return .converted(result)
    }

    /// Foundation's algorithm; the reference for `convertFromSnakeCase`.
    static func convertFromSnakeCaseReference(_ stringKey: String) -> String {
        guard !stringKey.isEmpty else { return stringKey }

        // Find the first non-underscore character
        guard let firstNonUnderscore = stringKey.firstIndex(where: { $0 != "_" }) else {
            // Reached the end without finding an _
            return stringKey
        }

        // Find the last non-underscore character
        var lastNonUnderscore = stringKey.index(before: stringKey.endIndex)
        while lastNonUnderscore > firstNonUnderscore && stringKey[lastNonUnderscore] == "_" {
            stringKey.formIndex(before: &lastNonUnderscore)
        }

        let keyRange = firstNonUnderscore...lastNonUnderscore
        let leadingUnderscoreRange = stringKey.startIndex..<firstNonUnderscore
        let trailingUnderscoreRange = stringKey.index(after: lastNonUnderscore)..<stringKey.endIndex

        let components = stringKey[keyRange].split(separator: "_")
        let joinedString: String
        if components.count == 1 {
            // No underscores in key, leave the word as is - maybe already camel cased
            joinedString = String(stringKey[keyRange])
        } else {
            joinedString = ([components[0].lowercased()] + components[1...].map { $0.capitalized }).joined()
        }

        // Do a cheap isEmpty check before creating and appending potentially empty strings
        let result: String
        if (leadingUnderscoreRange.isEmpty && trailingUnderscoreRange.isEmpty) {
            result = joinedString
        } else if (!leadingUnderscoreRange.isEmpty && !trailingUnderscoreRange.isEmpty) {
            // Both leading and trailing underscores
            result = String(stringKey[leadingUnderscoreRange]) + joinedString + String(stringKey[trailingUnderscoreRange])
        } else if (!leadingUnderscoreRange.isEmpty) {
            // Just leading
            result = String(stringKey[leadingUnderscoreRange]) + joinedString
        } else {
            // Just trailing
            result = joinedString + String(stringKey[trailingUnderscoreRange])
        }
        return result
    }
}
