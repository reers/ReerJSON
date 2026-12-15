//
//  Copyright © 2024 swiftlang.
//  Licensed under the Apache License, Version 2.0 (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//  http://www.apache.org/licenses/LICENSE-2.0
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

open class ReerJSONEncoder {

    open var outputFormatting: JSONEncoder.OutputFormatting {
        get {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            return options.outputFormatting
        }
        _modify {
            optionsLock.lock()
            var value = options.outputFormatting
            defer {
                options.outputFormatting = value
                optionsLock.unlock()
            }
            yield &value
        }
        set {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            options.outputFormatting = newValue
        }
    }

    open var dateEncodingStrategy: JSONEncoder.DateEncodingStrategy {
        get {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            return options.dateEncodingStrategy
        }
        _modify {
            optionsLock.lock()
            var value = options.dateEncodingStrategy
            defer {
                options.dateEncodingStrategy = value
                optionsLock.unlock()
            }
            yield &value
        }
        set {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            options.dateEncodingStrategy = newValue
        }
    }

    open var dataEncodingStrategy: JSONEncoder.DataEncodingStrategy {
        get {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            return options.dataEncodingStrategy
        }
        _modify {
            optionsLock.lock()
            var value = options.dataEncodingStrategy
            defer {
                options.dataEncodingStrategy = value
                optionsLock.unlock()
            }
            yield &value
        }
        set {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            options.dataEncodingStrategy = newValue
        }
    }

    open var nonConformingFloatEncodingStrategy: JSONEncoder.NonConformingFloatEncodingStrategy {
        get {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            return options.nonConformingFloatEncodingStrategy
        }
        _modify {
            optionsLock.lock()
            var value = options.nonConformingFloatEncodingStrategy
            defer {
                options.nonConformingFloatEncodingStrategy = value
                optionsLock.unlock()
            }
            yield &value
        }
        set {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            options.nonConformingFloatEncodingStrategy = newValue
        }
    }

    open var keyEncodingStrategy: JSONEncoder.KeyEncodingStrategy {
        get {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            return options.keyEncodingStrategy
        }
        _modify {
            optionsLock.lock()
            var value = options.keyEncodingStrategy
            defer {
                options.keyEncodingStrategy = value
                optionsLock.unlock()
            }
            yield &value
        }
        set {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            options.keyEncodingStrategy = newValue
        }
    }

    @preconcurrency
    open var userInfo: [CodingUserInfoKey: any Sendable] {
        get {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            return options.userInfo
        }
        _modify {
            optionsLock.lock()
            var value = options.userInfo
            defer {
                options.userInfo = value
                optionsLock.unlock()
            }
            yield &value
        }
        set {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            options.userInfo = newValue
        }
    }

    struct Options {
        var outputFormatting: JSONEncoder.OutputFormatting = []
        var dateEncodingStrategy: JSONEncoder.DateEncodingStrategy = .deferredToDate
        var dataEncodingStrategy: JSONEncoder.DataEncodingStrategy = .base64
        var nonConformingFloatEncodingStrategy: JSONEncoder.NonConformingFloatEncodingStrategy = .throw
        var keyEncodingStrategy: JSONEncoder.KeyEncodingStrategy = .useDefaultKeys
        var userInfo: [CodingUserInfoKey: any Sendable] = [:]

        @inline(__always)
        var hasCustomStrategy: Bool {
            if case .custom = keyEncodingStrategy { return true }
            if case .custom = dateEncodingStrategy { return true }
            if case .custom = dataEncodingStrategy { return true }
            return false
        }
    }

    fileprivate var options = Options()
    fileprivate let optionsLock = LockedState<Void>()

    public init() {}

    func optionsSnapshot() -> Options {
        optionsLock.lock()
        defer { optionsLock.unlock() }
        return options
    }

    open func encode<T: Encodable>(_ value: T) throws -> Data {
        let options = optionsSnapshot()
        let outputFormatting = options.outputFormatting
        let escapeSlashes: Bool
        if #available(macOS 10.15, iOS 13.0, watchOS 6.0, tvOS 13.0, *) {
            escapeSlashes = !outputFormatting.contains(.withoutEscapingSlashes)
        } else {
            escapeSlashes = true
        }

        if !outputFormatting.contains(.prettyPrinted)
            && !outputFormatting.contains(.sortedKeys)
            && !options.hasCustomStrategy {
            do {
                return try DirectJSONEncoder.encode(value, options: options, escapeSlashes: escapeSlashes)
            } catch _EncoderFallbackError.fallbackToDOM {
                // Fall through to yyjson DOM encoder for duplicate keys, interleaved containers, or deep/wide objects.
            }
        }

        return try encodeWithDOM(value, options: options, escapeSlashes: escapeSlashes)
    }

    private func encodeWithDOM<T: Encodable>(
        _ value: T,
        options: Options,
        escapeSlashes: Bool
    ) throws -> Data {
        let doc = yyjson_mut_doc_new(nil)!
        defer { yyjson_mut_doc_free(doc) }
        
        let encoder = JSONEncoderImpl(doc: doc, codingPath: [], options: options)
        let outputFormatting = options.outputFormatting
        
        if let date = value as? Date {
            encoder.singleValue = try encoder.wrapDateValue(date, for: nil)
        } else if let data = value as? Data {
            encoder.singleValue = try encoder.wrapDataValue(data, for: nil)
        } else if let url = value as? URL {
            encoder.singleValue = encoder.wrapString(url.absoluteString)
        } else if let decimal = value as? Decimal {
            encoder.singleValue = yyjson_mut_rawcpy(doc, decimal.description)
        } else if value is _JSONStringDictionaryEncodableMarker, let dict = value as? [String: Encodable] {
            encoder.singleValue = try encoder.wrapStringKeyedDictValue(dict, for: nil)
        } else {
            try value.encode(to: encoder)
        }
        
        guard let root = encoder.takeValue() else {
            throw EncodingError.invalidValue(value, EncodingError.Context(
                codingPath: [],
                debugDescription: "Top-level \(T.self) did not encode any values."
            ))
        }
        
        if outputFormatting.contains(.sortedKeys) {
            sortObjectKeys(root)
        }
        
        yyjson_mut_doc_set_root(doc, root)
        
        var writeFlag: yyjson_write_flag = YYJSON_WRITE_NOFLAG | YYJSON_WRITE_LOWERCASE_HEX
        if outputFormatting.contains(.prettyPrinted) {
            writeFlag |= YYJSON_WRITE_PRETTY_TWO_SPACES
        }
        if escapeSlashes {
            writeFlag |= YYJSON_WRITE_ESCAPE_SLASHES
        }
        
        var len: Int = 0
        guard let cstr = yyjson_mut_write(doc, writeFlag, &len) else {
            throw EncodingError.invalidValue(value, EncodingError.Context(
                codingPath: [],
                debugDescription: "Unable to encode the given top-level value to JSON."
            ))
        }
        return Data(bytesNoCopy: cstr, count: len, deallocator: .free)
    }
    
    #if !os(Linux)
    @available(macOS 12, iOS 15, tvOS 15, watchOS 8, visionOS 1, *)
    open func encode<T: EncodableWithConfiguration>(
        _ value: T,
        configuration: T.EncodingConfiguration
    ) throws -> Data {
        let doc = yyjson_mut_doc_new(nil)!
        defer { yyjson_mut_doc_free(doc) }
        
        let encoder = JSONEncoderImpl(doc: doc, codingPath: [], options: optionsSnapshot())
        let outputFormatting = encoder.options.outputFormatting
        try value.encode(to: encoder, configuration: configuration)
        
        guard let root = encoder.takeValue() else {
            throw EncodingError.invalidValue(value, EncodingError.Context(
                codingPath: [],
                debugDescription: "Top-level \(T.self) did not encode any values."
            ))
        }
        
        if outputFormatting.contains(.sortedKeys) {
            sortObjectKeys(root)
        }
        
        yyjson_mut_doc_set_root(doc, root)
        
        var writeFlag: yyjson_write_flag = YYJSON_WRITE_NOFLAG | YYJSON_WRITE_LOWERCASE_HEX
        if outputFormatting.contains(.prettyPrinted) {
            writeFlag |= YYJSON_WRITE_PRETTY_TWO_SPACES
        }
        if !outputFormatting.contains(.withoutEscapingSlashes) {
            writeFlag |= YYJSON_WRITE_ESCAPE_SLASHES
        }
        
        var len: Int = 0
        guard let cstr = yyjson_mut_write(doc, writeFlag, &len) else {
            throw EncodingError.invalidValue(value, EncodingError.Context(
                codingPath: [],
                debugDescription: "Unable to encode the given top-level value to JSON."
            ))
        }
        return Data(bytesNoCopy: cstr, count: len, deallocator: .free)
    }
    
    @available(macOS 12, iOS 15, tvOS 15, watchOS 8, visionOS 1, *)
    open func encode<T, C>(
        _ value: T,
        configuration: C.Type
    ) throws -> Data
    where T: EncodableWithConfiguration,
          C: EncodingConfigurationProviding,
          T.EncodingConfiguration == C.EncodingConfiguration {
        try encode(value, configuration: C.encodingConfiguration)
    }
    #endif
    
    // MARK: - In-place sort (no tree rebuild, no extra allocation)
    
    private func sortObjectKeys(_ val: UnsafeMutablePointer<yyjson_mut_val>) {
        typealias MutVal = UnsafeMutablePointer<yyjson_mut_val>
        typealias Pair = (keyVal: MutVal, val: MutVal, keyStr: UnsafePointer<CChar>)

        if yyjson_mut_is_obj(val) {
            withTemporaryAllocation(of: Pair.self, capacity: Int(yyjson_mut_obj_size(val))) { pairs in
                var iter = yyjson_mut_obj_iter()
                guard yyjson_mut_obj_iter_init(val, &iter) else { return }

                while let keyPtr = yyjson_mut_obj_iter_next(&iter) {
                    guard let valPtr = yyjson_mut_obj_iter_get_val(keyPtr),
                          let keyStr = yyjson_mut_get_str(keyPtr) else { continue }
                    pairs.append((keyPtr, valPtr, keyStr))
                }

                pairs.withUnsafeMutableBufferPointer { storage, initializedCount in
                    var initialized = UnsafeMutableBufferPointer(
                        start: storage.baseAddress,
                        count: initializedCount
                    )
                    initialized.sort { strcmp($0.keyStr, $1.keyStr) < 0 }

                    yyjson_mut_obj_clear(val)

                    for pair in initialized {
                        sortObjectKeys(pair.val)
                        yyjson_mut_obj_add(val, pair.keyVal, pair.val)
                    }
                }
            }
        } else if yyjson_mut_is_arr(val) {
            var iter = yyjson_mut_arr_iter()
            guard yyjson_mut_arr_iter_init(val, &iter) else { return }
            while let elem = yyjson_mut_arr_iter_next(&iter) {
                sortObjectKeys(elem)
            }
        }
    }
}
