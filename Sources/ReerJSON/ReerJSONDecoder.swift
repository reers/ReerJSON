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

open class ReerJSONDecoder {
    /// The strategy to use in decoding dates. Defaults to `.deferredToDate`.
    open var dateDecodingStrategy: JSONDecoder.DateDecodingStrategy {
        get {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            return options.dateDecodingStrategy
        }
        _modify {
            optionsLock.lock()
            var value = options.dateDecodingStrategy
            defer {
                options.dateDecodingStrategy = value
                optionsLock.unlock()
            }
            yield &value
        }
        set {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            options.dateDecodingStrategy = newValue
        }
    }

    /// The strategy to use in decoding binary data. Defaults to `.base64`.
    open var dataDecodingStrategy: JSONDecoder.DataDecodingStrategy {
        get {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            return options.dataDecodingStrategy
        }
        _modify {
            optionsLock.lock()
            var value = options.dataDecodingStrategy
            defer {
                options.dataDecodingStrategy = value
                optionsLock.unlock()
            }
            yield &value
        }
        set {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            options.dataDecodingStrategy = newValue
        }
    }

    /// The strategy to use in decoding non-conforming numbers. Defaults to `.throw`.
    open var nonConformingFloatDecodingStrategy: JSONDecoder.NonConformingFloatDecodingStrategy {
        get {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            return options.nonConformingFloatDecodingStrategy
        }
        _modify {
            optionsLock.lock()
            var value = options.nonConformingFloatDecodingStrategy
            defer {
                options.nonConformingFloatDecodingStrategy = value
                optionsLock.unlock()
            }
            yield &value
        }
        set {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            options.nonConformingFloatDecodingStrategy = newValue
        }
    }

    /// The strategy to use for decoding keys. Defaults to `.useDefaultKeys`.
    open var keyDecodingStrategy: JSONDecoder.KeyDecodingStrategy {
        get {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            return options.keyDecodingStrategy
        }
        _modify {
            optionsLock.lock()
            var value = options.keyDecodingStrategy
            defer {
                options.keyDecodingStrategy = value
                optionsLock.unlock()
            }
            yield &value
        }
        set {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            options.keyDecodingStrategy = newValue
        }
    }

    /// Contextual user-provided information for use during decoding.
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
    
    /// Set to `true` to allow parsing of JSON5. Defaults to `false`.
    open var allowsJSON5: Bool {
        get {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            return options.json5
        }
        set {
            optionsLock.lock()
            defer { optionsLock.unlock() }
            options.json5 = newValue
        }
    }

    /// Options set on the top-level encoder to pass down the decoding hierarchy.
    struct Options: Sendable {
        var dateDecodingStrategy: JSONDecoder.DateDecodingStrategy = .deferredToDate
        var dataDecodingStrategy: JSONDecoder.DataDecodingStrategy = .base64
        var nonConformingFloatDecodingStrategy: JSONDecoder.NonConformingFloatDecodingStrategy = .throw
        var keyDecodingStrategy: JSONDecoder.KeyDecodingStrategy = .useDefaultKeys
        var userInfo: [CodingUserInfoKey: any Sendable] = [:]
        var json5: Bool = false
    }

    /// The options set on the top-level decoder.
    fileprivate var options = Options()
    fileprivate let optionsLock = LockedState<Void>()

    func optionsSnapshot() -> Options {
        optionsLock.lock()
        defer { optionsLock.unlock() }
        return options
    }

    // MARK: - Constructing a JSON Decoder

    /// Initializes `self` with default strategies.
    public init() {}
    
    // MARK: - Decoding Values

    /// Decodes a top-level value of the given type from the given JSON representation.
    ///
    /// - parameter type: The type of the value to decode.
    /// - parameter data: The data to decode from.
    /// - parameter path: The decoding container path, `["user", "info"]`
    /// - returns: A value of the requested type.
    /// - throws: `DecodingError.dataCorrupted` if values requested from the payload are corrupted, or if the given data is not valid JSON.
    /// - throws: An error if any value throws an error during decoding.
    open func decode<T: Decodable>(_ type: T.Type, from data: Data, path: [String] = []) throws -> T {
        let options = optionsSnapshot()
        var flag: yyjson_read_flag = YYJSON_READ_BIGNUM_AS_RAW
        if options.json5 {
            flag |= YYJSON_READ_JSON5
        }
        do {
            return try decodeWithFlags(type, from: data, path: path, options: options, flags: flag, canReparseRaw: true)
        } catch _DecoderFallbackError.needsRawNumbers {
            var rawFlag: yyjson_read_flag = YYJSON_READ_NUMBER_AS_RAW
            if options.json5 {
                rawFlag |= YYJSON_READ_JSON5
            }
            return try decodeWithFlags(type, from: data, path: path, options: options, flags: rawFlag, canReparseRaw: false)
        }
    }

    @inline(__always)
    private func decodeWithFlags<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        path: [String],
        options: Options,
        flags: yyjson_read_flag,
        canReparseRaw: Bool
    ) throws -> T {
        let doc = yyReadDocument(from: data, flags: flags)
        guard let doc else {
            return try decodeWithFoundationDecoder(type, from: data, options: options)
        }
        
        defer {
            yyjson_doc_free(doc)
        }
        
        var pointer = yyjson_doc_get_root(doc)
        if !path.isEmpty {
            for key in path {
                var k = key
                pointer = k.withUTF8 { buf in
                    if let base = buf.baseAddress {
                        return yyjson_obj_getn(pointer, base, buf.count)
                    }
                    return yyjson_obj_getn(pointer, "", 0)
                }
            }
        }
        
        return try JSONDecoderImpl.decodeRoot(
            type,
            rootPtr: pointer,
            options: options,
            canReparseRaw: canReparseRaw
        )
    }

    func decodeParsedValue<T: Decodable>(_ type: T.Type, from value: JSONValue, path: [String] = []) throws -> T {
        try Self.decodeParsedValue(type, from: value, path: path, options: optionsSnapshot())
    }

    static func decodeParsedValue<T: Decodable>(
        _ type: T.Type,
        from value: JSONValue,
        path: [String] = [],
        options: Options
    ) throws -> T {
        var pointer = value.rawValue
        if !path.isEmpty {
            for key in path {
                var k = key
                pointer = k.withUTF8 { buf in
                    if let base = buf.baseAddress {
                        return yyjson_obj_getn(pointer, base, buf.count)
                    }
                    return yyjson_obj_getn(pointer, "", 0)
                }
            }
        }

        return try JSONDecoderImpl.decodeRoot(
            type,
            rootPtr: pointer,
            options: options,
            canReparseRaw: false
        )
    }
    
    /// Decodes a top-level value of the given type from the given JSON representation.
    ///
    /// - parameter type: The type of the value to decode.
    /// - parameter data: The data to decode from.
    /// - parameter path: The decoding container path, `"user.info"`
    /// - returns: A value of the requested type.
    /// - throws: `DecodingError.dataCorrupted` if values requested from the payload are corrupted, or if the given data is not valid JSON.
    /// - throws: An error if any value throws an error during decoding.
    open func decode<T: Decodable>(_ type: T.Type, from data: Data, path: String) throws -> T {
        return try decode(
            type,
            from: data,
            path: path.components(separatedBy: CharacterSet(charactersIn: "."))
        )
    }
    
    #if !os(Linux)
    @available(macOS 12, iOS 15, tvOS 15, watchOS 8, visionOS 1, *)
    open func decode<T: DecodableWithConfiguration>(
        _ type: T.Type,
        from data: Data,
        path: [String] = [],
        configuration: T.DecodingConfiguration
    ) throws -> T {
        let options = optionsSnapshot()
        var flag: yyjson_read_flag = YYJSON_READ_BIGNUM_AS_RAW
        if options.json5 {
            flag |= YYJSON_READ_JSON5
        }
        do {
            return try decodeWithFlags(type, from: data, path: path, options: options, configuration: configuration, flags: flag, canReparseRaw: true)
        } catch _DecoderFallbackError.needsRawNumbers {
            var rawFlag: yyjson_read_flag = YYJSON_READ_NUMBER_AS_RAW
            if options.json5 {
                rawFlag |= YYJSON_READ_JSON5
            }
            return try decodeWithFlags(type, from: data, path: path, options: options, configuration: configuration, flags: rawFlag, canReparseRaw: false)
        }
    }

    @available(macOS 12, iOS 15, tvOS 15, watchOS 8, visionOS 1, *)
    private func decodeWithFlags<T: DecodableWithConfiguration>(
        _ type: T.Type,
        from data: Data,
        path: [String],
        options: Options,
        configuration: T.DecodingConfiguration,
        flags: yyjson_read_flag,
        canReparseRaw: Bool
    ) throws -> T {
        let doc = yyReadDocument(from: data, flags: flags)
        guard let doc else {
            if #available(macOS 14, iOS 17, tvOS 17, watchOS 10, visionOS 1, *) {
                return try decodeWithFoundationDecoder(type, from: data, options: options, configuration: configuration)
            } else {
                throw DecodingError.dataCorrupted(.init(
                    codingPath: [],
                    debugDescription: "Read yyjson_doc failed."
                ))
            }
        }
        
        defer {
            yyjson_doc_free(doc)
        }
        
        var pointer = yyjson_doc_get_root(doc)
        if !path.isEmpty {
            for key in path {
                var k = key
                pointer = k.withUTF8 { buf in
                    if let base = buf.baseAddress {
                        return yyjson_obj_getn(pointer, base, buf.count)
                    }
                    return yyjson_obj_getn(pointer, "", 0)
                }
            }
        }
        
        return try JSONDecoderImpl.decodeRoot(
            type,
            rootPtr: pointer,
            options: options,
            configuration: configuration,
            canReparseRaw: canReparseRaw
        )
    }
    
    @available(macOS 12, iOS 15, tvOS 15, watchOS 8, visionOS 1, *)
    open func decode<T, C>(
        _ type: T.Type,
        from data: Data,
        path: [String] = [],
        configuration: C.Type
    ) throws -> T
    where T: DecodableWithConfiguration,
          C: DecodingConfigurationProviding,
          T.DecodingConfiguration == C.DecodingConfiguration {
        try decode(type, from: data, configuration: C.decodingConfiguration)
    }
    #endif
    
    func decodeWithFoundationDecoder<T : Decodable>(
        _ type: T.Type,
        from data: Data,
        options: Options
    ) throws -> T {
        let decoder = Foundation.JSONDecoder()
        configure(decoder, with: options)
        return try decoder.decode(type, from: data)
    }

    private func configure(_ decoder: Foundation.JSONDecoder, with options: Options) {
        decoder.dataDecodingStrategy = options.dataDecodingStrategy
        decoder.dateDecodingStrategy = options.dateDecodingStrategy
        decoder.keyDecodingStrategy = options.keyDecodingStrategy
        decoder.nonConformingFloatDecodingStrategy = options.nonConformingFloatDecodingStrategy
        decoder.userInfo = options.userInfo
        #if !os(Linux)
        if #available(macOS 12.0, iOS 15.0, tvOS 15.0, watchOS 8.0, visionOS 1, *) {
            decoder.allowsJSON5 = options.json5
        }
        #endif
    }
    
    #if !os(Linux)
    @available(macOS 14, iOS 17, tvOS 17, watchOS 10, visionOS 1, *)
    func decodeWithFoundationDecoder<T : DecodableWithConfiguration>(
        _ type: T.Type,
        from data: Data,
        options: Options,
        configuration: T.DecodingConfiguration
    ) throws -> T {
        let decoder = Foundation.JSONDecoder()
        configure(decoder, with: options)
        return try decoder.decode(type, from: data, configuration: configuration)
    }
    #endif
}
