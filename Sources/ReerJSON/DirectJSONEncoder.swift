//
//  DirectJSONEncoder.swift
//  ReerJSON
//
//  Zero-DOM, zero-ARC direct UTF-8 byte-stream JSON encoder.
//  Falls back transparently to yyjson DOM for duplicate keys, interleaved
//  nested/super containers, prettyPrinted, or sortedKeys.
//

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(CRT)
import CRT
#endif

// MARK: - Internal Fallback Sentinel

enum _EncoderFallbackError: Error {
    case fallbackToDOM
}

// MARK: - Lookup Tables

private let _twoDigitTable: StaticString =
    "00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899"

private let _hexTable: StaticString = "0123456789abcdef"

private let _base64Table: StaticString =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

/// 256-byte lookup table: 1 if byte requires JSON escaping (without escaping '/').
private nonisolated(unsafe) let _escapeTableNoSlash: UnsafePointer<UInt8> = {
    let ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
    ptr.initialize(repeating: 0, count: 256)
    for i in 0..<0x20 { ptr[i] = 1 }
    ptr[0x22] = 1 // '"'
    ptr[0x5C] = 1 // '\'
    return UnsafePointer(ptr)
}()

/// 256-byte lookup table: 1 if byte requires JSON escaping (with escaping '/').
private nonisolated(unsafe) let _escapeTableWithSlash: UnsafePointer<UInt8> = {
    let ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
    ptr.initialize(repeating: 0, count: 256)
    for i in 0..<0x20 { ptr[i] = 1 }
    ptr[0x22] = 1 // '"'
    ptr[0x2F] = 1 // '/'
    ptr[0x5C] = 1 // '\'
    return UnsafePointer(ptr)
}()

// MARK: - String Dictionary Fast Protocol

private protocol _DirectStringDictionaryEncodable {
    func _encodeDirectStringDictionary(state: UnsafeMutablePointer<_DirectEncodingState>) throws
}

extension Dictionary: _DirectStringDictionaryEncodable where Key == String, Value: Encodable {
    fileprivate func _encodeDirectStringDictionary(state: UnsafeMutablePointer<_DirectEncodingState>) throws {
        state.pointee.raw.writeByte(0x7B) // '{'
        var first = true
        for (k, v) in self {
            let leadingComma = !first
            let keyStart = state.pointee.raw.count &+ (leadingComma ? 2 : 1)
            state.pointee.raw.writeKeyElement(k, leadingComma: leadingComma)
            let keyLen = (state.pointee.raw.count &- 2) &- keyStart
            first = false
            try state.pointee.encodeValueWithPath(
                v,
                pathOffset: Int32(keyStart),
                pathLenOrIndex: Int32(keyLen),
                fallbackKey: state.pointee.useDefaultKeys ? nil : _CodingKey(stringValue: k)
            )
        }
        state.pointee.raw.writeByte(0x7D) // '}'
    }
}

// MARK: - Contiguous Raw UTF-8 Buffer (NEON SIMD16 String Escaping + Zero-Copy Data Handoff)

private struct _RawEncodeBuffer {
    var buffer: UnsafeMutablePointer<UInt8>
    var capacity: Int
    var count: Int = 0
    var ownsBuffer: Bool
    let escapeSlashes: Bool

    @inline(__always)
    init(stackBuffer: UnsafeMutablePointer<UInt8>, capacity: Int, escapeSlashes: Bool) {
        self.buffer = stackBuffer
        self.capacity = capacity
        self.ownsBuffer = false
        self.escapeSlashes = escapeSlashes
    }

    @inline(__always)
    mutating func deallocate() {
        if ownsBuffer {
            free(buffer)
            ownsBuffer = false
            count = 0
            capacity = 0
        }
    }

    @inline(__always)
    mutating func finishData() -> Data {
        let len = count
        count = 0
        if !ownsBuffer {
            return Data(bytes: buffer, count: len)
        }
        ownsBuffer = false
        let ptr = buffer
        capacity = 0
        return Data(bytesNoCopy: ptr, count: len, deallocator: .free)
    }

    @inline(__always)
    mutating func ensureCapacity(_ additional: Int) {
        let needed = count &+ additional
        if _slowPath(needed > capacity) {
            grow(minCapacity: needed)
        }
    }

    @inline(never)
    mutating func grow(minCapacity: Int) {
        var newCap = capacity &<< 1
        if newCap < minCapacity {
            newCap = minCapacity &+ (minCapacity &>> 1)
        }
        if newCap < 2048 { newCap = 2048 }
        if !ownsBuffer {
            guard let raw = malloc(newCap) else {
                fatalError("ReerJSON failed to allocate \(newCap) bytes")
            }
            if count > 0 {
                memcpy(raw, buffer, count)
            }
            buffer = raw.assumingMemoryBound(to: UInt8.self)
            capacity = newCap
            ownsBuffer = true
            return
        }
        guard let raw = realloc(buffer, newCap) else {
            fatalError("ReerJSON failed to grow buffer to \(newCap) bytes")
        }
        buffer = raw.assumingMemoryBound(to: UInt8.self)
        capacity = newCap
    }

    @inline(__always)
    mutating func writeByte(_ byte: UInt8) {
        ensureCapacity(1)
        buffer[count] = byte
        count &+= 1
    }

    @inline(__always)
    mutating func writeNull() {
        ensureCapacity(4)
        let p = buffer.advanced(by: count)
        p[0] = 0x6E; p[1] = 0x75; p[2] = 0x6C; p[3] = 0x6C
        count &+= 4
    }

    @inline(__always)
    mutating func writeBool(_ value: Bool) {
        if value {
            ensureCapacity(4)
            let p = buffer.advanced(by: count)
            p[0] = 0x74; p[1] = 0x72; p[2] = 0x75; p[3] = 0x65
            count &+= 4
        } else {
            ensureCapacity(5)
            let p = buffer.advanced(by: count)
            p[0] = 0x66; p[1] = 0x61; p[2] = 0x6C; p[3] = 0x73; p[4] = 0x65
            count &+= 5
        }
    }

    // MARK: - Integer Formatting (2-digit lookup table)

    @inline(__always)
    mutating func writeInt64(_ value: Int64) {
        if value >= 0 {
            writeUInt64(UInt64(bitPattern: value))
        } else {
            ensureCapacity(21)
            buffer[count] = 0x2D // '-'
            count &+= 1
            writeUInt64Unchecked(0 &- UInt64(bitPattern: value))
        }
    }

    @inline(__always)
    mutating func writeUInt64(_ value: UInt64) {
        ensureCapacity(20)
        writeUInt64Unchecked(value)
    }

    @inline(__always)
    mutating func writeUInt64Unchecked(_ value: UInt64) {
        if value < 10 {
            buffer[count] = UInt8(0x30 &+ value)
            count &+= 1
            return
        }
        if value < 100 {
            let idx = Int(value) &<< 1
            _twoDigitTable.withUTF8Buffer { tbl in
                buffer[count] = tbl[idx]
                buffer[count &+ 1] = tbl[idx &+ 1]
            }
            count &+= 2
            return
        }
        var tmp = (
            UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
            UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
            UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0),
            UInt8(0), UInt8(0), UInt8(0), UInt8(0), UInt8(0)
        )
        withUnsafeMutableBytes(of: &tmp) { rawBuf in
            let dst = rawBuf.baseAddress!.assumingMemoryBound(to: UInt8.self)
            var pos = 20
            var v = value
            _twoDigitTable.withUTF8Buffer { tbl in
                let t = tbl.baseAddress!
                while v >= 100 {
                    let q = v / 100
                    let r = Int(v &- q &* 100) &<< 1
                    v = q
                    pos &-= 2
                    dst[pos] = t[r]
                    dst[pos &+ 1] = t[r &+ 1]
                }
                if v >= 10 {
                    let r = Int(v) &<< 1
                    pos &-= 2
                    dst[pos] = t[r]
                    dst[pos &+ 1] = t[r &+ 1]
                } else {
                    pos &-= 1
                    dst[pos] = UInt8(0x30 &+ v)
                }
            }
            let len = 20 &- pos
            memcpy(buffer.advanced(by: count), dst.advanced(by: pos), len)
            count &+= len
        }
    }

    // MARK: - Floating-Point Formatting (Ryu d2s + Foundation integer-value parity)

    @inline(__always)
    mutating func writeFiniteDoubleUnchecked(_ value: Double) {
        if value == 0 {
            if value.sign == .minus {
                buffer[count] = 0x2D
                buffer[count &+ 1] = 0x30
                count &+= 2
            } else {
                buffer[count] = 0x30
                count &+= 1
            }
            return
        }
        let absVal = value.magnitude
        if absVal < 9_007_199_254_740_992.0 {
            let truncated = value.rounded(.towardZero)
            if truncated == value {
                let iv = Int64(truncated)
                if iv >= 0 {
                    writeUInt64Unchecked(UInt64(bitPattern: iv))
                } else {
                    buffer[count] = 0x2D
                    count &+= 1
                    writeUInt64Unchecked(0 &- UInt64(bitPattern: iv))
                }
                return
            }
        }
        count &+= RyuDouble.write(value, to: buffer.advanced(by: count))
    }

    @inline(__always)
    mutating func writeFiniteDouble(_ value: Double) {
        ensureCapacity(32)
        writeFiniteDoubleUnchecked(value)
    }

    @inline(__always)
    mutating func writeFiniteFloat(_ value: Float) {
        if value == 0 {
            if value.sign == .minus {
                ensureCapacity(2)
                buffer[count] = 0x2D
                buffer[count &+ 1] = 0x30
                count &+= 2
            } else {
                writeByte(0x30)
            }
            return
        }
        let absVal = value.magnitude
        if absVal < 16_777_216.0 {
            let truncated = value.rounded(.towardZero)
            if truncated == value {
                writeInt64(Int64(truncated))
                return
            }
        }
        var str = value.description
        str.withUTF8 { utf8 in
            let len = utf8.count
            ensureCapacity(len)
            if let base = utf8.baseAddress {
                memcpy(buffer.advanced(by: count), base, len)
            }
            count &+= len
        }
    }

    // MARK: - String & Key Writing (SIMD16 NEON Fast Path for BOTH escapeSlashes true & false!)

    @inline(__always)
    mutating func writeKeyElement(_ key: String, leadingComma: Bool) {
        var copy = key
        copy.withUTF8 { utf8 in
            writeKeyUTF8(utf8, leadingComma: leadingComma)
        }
    }

    @inline(__always)
    mutating func writeKeyUTF8(_ utf8: UnsafeBufferPointer<UInt8>, leadingComma: Bool) {
        let len = utf8.count
        ensureCapacity(len &+ 4)
        var dstPos = count
        if leadingComma {
            buffer[dstPos] = 0x2C // ','
            dstPos &+= 1
        }
        buffer[dstPos] = 0x22 // '"'
        dstPos &+= 1
        if _fastPath(len > 0), let src = utf8.baseAddress {
            dstPos = writeStringBytes(src: src, len: len, dstPos: dstPos, tailReserve: 2)
        }
        buffer[dstPos] = 0x22 // '"'
        buffer[dstPos &+ 1] = 0x3A // ':'
        count = dstPos &+ 2
    }

    @inline(__always)
    mutating func writeString(_ string: String) {
        var copy = string
        copy.withUTF8 { utf8 in
            let len = utf8.count
            ensureCapacity(len &+ 2)
            var dstPos = count
            buffer[dstPos] = 0x22 // '"'
            dstPos &+= 1
            if _fastPath(len > 0), let src = utf8.baseAddress {
                dstPos = writeStringBytes(src: src, len: len, dstPos: dstPos, tailReserve: 1)
            }
            buffer[dstPos] = 0x22 // '"'
            count = dstPos &+ 1
        }
    }

    /// Copies `src[0..<len]` into `buffer[dstPos...]` assuming at least `len + tailReserve` bytes
    /// of free capacity are already available, escaping on demand. Returns new `dstPos`.
    @inline(__always)
    private mutating func writeStringBytes(
        src: UnsafePointer<UInt8>,
        len: Int,
        dstPos startDst: Int,
        tailReserve: Int
    ) -> Int {
        var i = 0
        var dstPos = startDst

        if escapeSlashes {
            if len >= 16 {
                let vCtrl = SIMD16<UInt8>(repeating: 0x20)
                let vQuote = SIMD16<UInt8>(repeating: 0x22)
                let vSlash = SIMD16<UInt8>(repeating: 0x2F)
                let vBackslash = SIMD16<UInt8>(repeating: 0x5C)
                while i &+ 16 <= len {
                    let v = UnsafeRawPointer(src.advanced(by: i)).loadUnaligned(as: SIMD16<UInt8>.self)
                    let mask = (v .< vCtrl) .| (v .== vQuote) .| (v .== vSlash) .| (v .== vBackslash)
                    if _fastPath(!any(mask)) {
                        UnsafeMutableRawPointer(buffer.advanced(by: dstPos)).storeBytes(of: v, as: SIMD16<UInt8>.self)
                        dstPos &+= 16
                        i &+= 16
                    } else {
                        count = dstPos
                        writeEscapedTailWithSlash(src: src, len: len, from: i)
                        ensureCapacity(tailReserve)
                        return count
                    }
                }
            }
            let tbl = _escapeTableWithSlash
            while i < len {
                let b = src[i]
                if _slowPath(tbl[Int(b)] != 0) {
                    count = dstPos
                    writeEscapedTailWithSlash(src: src, len: len, from: i)
                    ensureCapacity(tailReserve)
                    return count
                }
                buffer[dstPos] = b
                dstPos &+= 1
                i &+= 1
            }
        } else {
            if len >= 16 {
                let vCtrl = SIMD16<UInt8>(repeating: 0x20)
                let vQuote = SIMD16<UInt8>(repeating: 0x22)
                let vBackslash = SIMD16<UInt8>(repeating: 0x5C)
                while i &+ 16 <= len {
                    let v = UnsafeRawPointer(src.advanced(by: i)).loadUnaligned(as: SIMD16<UInt8>.self)
                    let mask = (v .< vCtrl) .| (v .== vQuote) .| (v .== vBackslash)
                    if _fastPath(!any(mask)) {
                        UnsafeMutableRawPointer(buffer.advanced(by: dstPos)).storeBytes(of: v, as: SIMD16<UInt8>.self)
                        dstPos &+= 16
                        i &+= 16
                    } else {
                        count = dstPos
                        writeEscapedTailNoSlash(src: src, len: len, from: i)
                        ensureCapacity(tailReserve)
                        return count
                    }
                }
            }
            let tbl = _escapeTableNoSlash
            while i < len {
                let b = src[i]
                if _slowPath(tbl[Int(b)] != 0) {
                    count = dstPos
                    writeEscapedTailNoSlash(src: src, len: len, from: i)
                    ensureCapacity(tailReserve)
                    return count
                }
                buffer[dstPos] = b
                dstPos &+= 1
                i &+= 1
            }
        }
        return dstPos
    }

    @inline(never)
    private mutating func writeEscapedTailWithSlash(src: UnsafePointer<UInt8>, len: Int, from start: Int) {
        let tbl = _escapeTableWithSlash
        // Pre-reserve 2x remaining bytes (covers '/', '"', '\\', '\n', '\r', '\t' without per-char capacity checks)
        ensureCapacity((len &- start) &* 2 &+ 6)
        var dstPos = count
        var i = start
        while i < len {
            let b = src[i]
            if tbl[Int(b)] == 0 {
                buffer[dstPos] = b
                dstPos &+= 1
            } else if b == 0x2F { // '/' — overwhelmingly the most common escape (URLs)
                buffer[dstPos] = 0x5C
                buffer[dstPos &+ 1] = 0x2F
                dstPos &+= 2
            } else {
                count = dstPos
                writeEscapedByte(b)
                dstPos = count
                let rem = (len &- i &- 1) &* 2 &+ 6
                if _slowPath(dstPos &+ rem > capacity) {
                    ensureCapacity(rem)
                }
            }
            i &+= 1
        }
        count = dstPos
    }

    @inline(never)
    private mutating func writeEscapedTailNoSlash(src: UnsafePointer<UInt8>, len: Int, from start: Int) {
        let tbl = _escapeTableNoSlash
        ensureCapacity((len &- start) &* 2 &+ 6)
        var dstPos = count
        var i = start
        while i < len {
            let b = src[i]
            if tbl[Int(b)] == 0 {
                buffer[dstPos] = b
                dstPos &+= 1
            } else {
                count = dstPos
                writeEscapedByte(b)
                dstPos = count
                let rem = (len &- i &- 1) &* 2 &+ 6
                if _slowPath(dstPos &+ rem > capacity) {
                    ensureCapacity(rem)
                }
            }
            i &+= 1
        }
        count = dstPos
    }

    @inline(__always)
    private mutating func writeEscapedByte(_ b: UInt8) {
        switch b {
        case 0x22: // '"'
            ensureCapacity(2); buffer[count] = 0x5C; buffer[count &+ 1] = 0x22; count &+= 2
        case 0x5C: // '\'
            ensureCapacity(2); buffer[count] = 0x5C; buffer[count &+ 1] = 0x5C; count &+= 2
        case 0x2F: // '/'
            ensureCapacity(2); buffer[count] = 0x5C; buffer[count &+ 1] = 0x2F; count &+= 2
        case 0x08: // '\b'
            ensureCapacity(2); buffer[count] = 0x5C; buffer[count &+ 1] = 0x62; count &+= 2
        case 0x0C: // '\f'
            ensureCapacity(2); buffer[count] = 0x5C; buffer[count &+ 1] = 0x66; count &+= 2
        case 0x0A: // '\n'
            ensureCapacity(2); buffer[count] = 0x5C; buffer[count &+ 1] = 0x6E; count &+= 2
        case 0x0D: // '\r'
            ensureCapacity(2); buffer[count] = 0x5C; buffer[count &+ 1] = 0x72; count &+= 2
        case 0x09: // '\t'
            ensureCapacity(2); buffer[count] = 0x5C; buffer[count &+ 1] = 0x74; count &+= 2
        default:
            ensureCapacity(6)
            let p = buffer.advanced(by: count)
            p[0] = 0x5C; p[1] = 0x75; p[2] = 0x30; p[3] = 0x30
            _hexTable.withUTF8Buffer { hex in
                p[4] = hex[Int(b >> 4)]
                p[5] = hex[Int(b & 0x0F)]
            }
            count &+= 6
        }
    }

    // MARK: - Pure-Swift ISO-8601 & Base64 Writers

    /// Writes `"YYYY-MM-DDTHH:MM:SSZ"` directly into buffer (matching Foundation `.iso8601`).
    @inline(__always)
    mutating func writeISO8601Date(_ date: Date) {
        let secDouble = date.timeIntervalSince1970
        // Guard against out-of-range dates (< year 0 or > year 9999)
        guard secDouble >= -62135596800.0 && secDouble < 253402300800.0 else {
            writeString(_iso8601Formatter.string(from: date))
            return
        }
        // Foundation's ISO8601DateFormatter truncates toward negative infinity (floor).
        let totalSec = Int64(floor(secDouble))
        var days = totalSec / 86400
        var rem = totalSec &- days &* 86400
        if rem < 0 {
            rem &+= 86400
            days &-= 1
        }
        let hour = Int(rem / 3600)
        rem &-= Int64(hour) &* 3600
        let minute = Int(rem / 60)
        let second = Int(rem &- Int64(minute) &* 60)

        // Howard Hinnant's civil_from_days
        let z = days &+ 719468
        let era = (z >= 0 ? z : z &- 146096) / 146097
        let doe = UInt64(z &- era &* 146097)
        let yoe = (doe &- doe / 1460 &+ doe / 36524 &- doe / 146096) / 365
        let y = Int64(yoe) &+ era &* 400
        let doy = doe &- (365 &* yoe &+ yoe / 4 &- yoe / 100)
        let mp = (5 &* doy &+ 2) / 153
        let day = Int(doy &- (153 &* mp &+ 2) / 5 &+ 1)
        let month = Int(mp < 10 ? mp &+ 3 : mp &- 9)
        let year = Int(y &+ (month <= 2 ? 1 : 0))

        guard year >= 0 && year <= 9999 else {
            writeString(_iso8601Formatter.string(from: date))
            return
        }

        ensureCapacity(22)
        let p = buffer.advanced(by: count)
        _twoDigitTable.withUTF8Buffer { tbl in
            let t = tbl.baseAddress!
            let yHi = (year / 100) &<< 1
            let yLo = (year % 100) &<< 1
            let mIdx = month &<< 1
            let dIdx = day &<< 1
            let hIdx = hour &<< 1
            let minIdx = minute &<< 1
            let sIdx = second &<< 1

            p[0] = 0x22 // '"'
            p[1] = t[yHi]; p[2] = t[yHi &+ 1]
            p[3] = t[yLo]; p[4] = t[yLo &+ 1]
            p[5] = 0x2D // '-'
            p[6] = t[mIdx]; p[7] = t[mIdx &+ 1]
            p[8] = 0x2D // '-'
            p[9] = t[dIdx]; p[10] = t[dIdx &+ 1]
            p[11] = 0x54 // 'T'
            p[12] = t[hIdx]; p[13] = t[hIdx &+ 1]
            p[14] = 0x3A // ':'
            p[15] = t[minIdx]; p[16] = t[minIdx &+ 1]
            p[17] = 0x3A // ':'
            p[18] = t[sIdx]; p[19] = t[sIdx &+ 1]
            p[20] = 0x5A // 'Z'
            p[21] = 0x22 // '"'
        }
        count &+= 22
    }

    /// Writes `data` as a quoted RFC 4648 Base64 JSON string directly into buffer.
    @inline(__always)
    mutating func writeBase64Data(_ data: Data) {
        let inLen = data.count
        let outLen = ((inLen &+ 2) / 3) &* 4
        // Note: Base64 uses '/', which must be escaped if `escapeSlashes` is true.
        if escapeSlashes {
            writeString(data.base64EncodedString())
            return
        }
        ensureCapacity(outLen &+ 2)
        buffer[count] = 0x22 // '"'
        var dstPos = count &+ 1
        if inLen > 0 {
            data.withUnsafeBytes { raw in
                guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                _base64Table.withUTF8Buffer { tbl in
                    let t = tbl.baseAddress!
                    var i = 0
                    while i &+ 3 <= inLen {
                        let b0 = Int(src[i])
                        let b1 = Int(src[i &+ 1])
                        let b2 = Int(src[i &+ 2])
                        buffer[dstPos] = t[b0 >> 2]
                        buffer[dstPos &+ 1] = t[((b0 & 0x03) << 4) | (b1 >> 4)]
                        buffer[dstPos &+ 2] = t[((b1 & 0x0F) << 2) | (b2 >> 6)]
                        buffer[dstPos &+ 3] = t[b2 & 0x3F]
                        dstPos &+= 4
                        i &+= 3
                    }
                    let rem = inLen &- i
                    if rem == 1 {
                        let b0 = Int(src[i])
                        buffer[dstPos] = t[b0 >> 2]
                        buffer[dstPos &+ 1] = t[(b0 & 0x03) << 4]
                        buffer[dstPos &+ 2] = 0x3D // '='
                        buffer[dstPos &+ 3] = 0x3D // '='
                        dstPos &+= 4
                    } else if rem == 2 {
                        let b0 = Int(src[i])
                        let b1 = Int(src[i &+ 1])
                        buffer[dstPos] = t[b0 >> 2]
                        buffer[dstPos &+ 1] = t[((b0 & 0x03) << 4) | (b1 >> 4)]
                        buffer[dstPos &+ 2] = t[(b1 & 0x0F) << 2]
                        buffer[dstPos &+ 3] = 0x3D // '='
                        dstPos &+= 4
                    }
                }
            }
        }
        buffer[dstPos] = 0x22 // '"'
        count = dstPos &+ 1
    }
}

// MARK: - Scope & Duplicate Key Tracking (Stack-Allocated, Zero Heap on Fast Path)

private let _maxDirectDepth = 32
private let _inlineKeyCapacity = 64
private let _wideObjectThreshold: Int32 = 32

private struct _ScopeMeta {
    static let kindNone: UInt8 = 0
    static let kindObject: UInt8 = 1
    static let kindArray: UInt8 = 2
    static let kindSingleValue: UInt8 = 3

    var kind: UInt8 = 0
    var hasElements: Bool = false
    var bloom: UInt64 = 0
    var keyStart: Int32 = 0
    var keyCount: Int32 = 0
    /// >= 0: raw.buffer offset of written key; -1: unkeyed element index; -2: none
    var pathKeyOffset: Int32 = -2
    var pathKeyLenOrIndex: Int32 = 0
}

private struct _KeyFingerprint {
    var offset: UInt32
    var length: UInt32
}

private struct _WideKeyBucket {
    var hash: UInt64
    var offset: UInt32
    var length: UInt32 // 0xFFFF_FFFF means empty slot
}

private enum _EncodePathStep {
    case key(any CodingKey)
    case index(Int)
}

// MARK: - Direct Encoding State (100% Bitwise-Trivial POD)

private struct _DirectEncodingState {
    var raw: _RawEncodeBuffer
    let optionsPtr: UnsafePointer<ReerJSONEncoder.Options>
    let useDefaultKeys: Bool
    let nonConformingThrow: Bool
    let hasInt128: Bool

    let scopes: UnsafeMutablePointer<_ScopeMeta>
    var keyEntries: UnsafeMutablePointer<_KeyFingerprint>
    var keyCapacity: Int32
    var ownsKeyEntries: Bool = false
    var keyTop: Int32 = 0
    var currentDepth: Int = 0

    // Lazy open-addressed hash table for wide objects (> 32 keys), allocated only on demand.
    var wideTable: UnsafeMutablePointer<_WideKeyBucket>? = nil
    var wideTableCap: Int = 0
    var wideTableOwnerDepth: Int = -1
    var wideTableKeyStart: Int32 = 0

    var pathDepth: Int = 0
    let overflowPathPtr: UnsafeMutablePointer<[_EncodePathStep]>

    var needsFallback: Bool = false

    @inline(__always)
    init(
        stackRawBuffer: UnsafeMutablePointer<UInt8>,
        stackRawCapacity: Int,
        optionsPtr: UnsafePointer<ReerJSONEncoder.Options>,
        escapeSlashes: Bool,
        scopes: UnsafeMutablePointer<_ScopeMeta>,
        keyEntries: UnsafeMutablePointer<_KeyFingerprint>,
        keyCapacity: Int32,
        overflowPathPtr: UnsafeMutablePointer<[_EncodePathStep]>
    ) {
        self.raw = _RawEncodeBuffer(stackBuffer: stackRawBuffer, capacity: stackRawCapacity, escapeSlashes: escapeSlashes)
        self.optionsPtr = optionsPtr
        if case .useDefaultKeys = optionsPtr.pointee.keyEncodingStrategy {
            self.useDefaultKeys = true
        } else {
            self.useDefaultKeys = false
        }
        self.nonConformingThrow = optionsPtr.pointee.nonConformingFloatEncodingStrategy.isThrow
        if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *) {
            self.hasInt128 = true
        } else {
            self.hasInt128 = false
        }
        self.scopes = scopes
        self.keyEntries = keyEntries
        self.keyCapacity = keyCapacity
        self.overflowPathPtr = overflowPathPtr
        self.scopes[0] = _ScopeMeta()
    }

    @inline(__always)
    mutating func deallocate() {
        raw.deallocate()
        if _slowPath(ownsKeyEntries) {
            free(keyEntries)
            ownsKeyEntries = false
        }
        if _slowPath(wideTable != nil) {
            free(wideTable)
            wideTable = nil
            wideTableCap = 0
        }
        if _slowPath(pathDepth > 0) {
            pathDepth = 0
            overflowPathPtr.pointee.removeAll(keepingCapacity: false)
        }
    }

    @inline(__always)
    var userInfo: [CodingUserInfoKey: Any] {
        if optionsPtr.pointee.userInfo.isEmpty { return [:] }
        return optionsPtr.pointee.userInfo
    }

    @inline(__always)
    mutating func pushKey(_ key: any CodingKey) {
        overflowPathPtr.pointee.append(.key(key))
        pathDepth &+= 1
    }

    @inline(__always)
    mutating func pushIndex(_ index: Int) {
        overflowPathPtr.pointee.append(.index(index))
        pathDepth &+= 1
    }

    @inline(__always)
    mutating func popPath() {
        pathDepth &-= 1
        overflowPathPtr.pointee.removeLast()
    }

    @inline(never)
    func buildCodingPath(appending key: (any CodingKey)? = nil) -> [CodingKey] {
        var result: [CodingKey] = []
        if useDefaultKeys {
            let depth = currentDepth
            result.reserveCapacity(depth + (key != nil ? 1 : 0))
            var d = 1
            while d <= depth {
                let s = scopes[d]
                if s.pathKeyOffset >= 0 {
                    let start = Int(s.pathKeyOffset)
                    let len = Int(s.pathKeyLenOrIndex)
                    let str = String(decoding: UnsafeBufferPointer(start: raw.buffer.advanced(by: start), count: len), as: UTF8.self)
                    result.append(_CodingKey(stringValue: str)!)
                } else if s.pathKeyOffset == -1 {
                    result.append(_CodingKey(index: Int(s.pathKeyLenOrIndex)))
                }
                d &+= 1
            }
        } else {
            let total = pathDepth
            result.reserveCapacity(total + (key != nil ? 1 : 0))
            for step in overflowPathPtr.pointee {
                switch step {
                case .key(let k): result.append(k)
                case .index(let idx): result.append(_CodingKey(index: idx))
                }
            }
        }
        if let key { result.append(key) }
        return result
    }

    @inline(never)
    private mutating func growKeyEntries() {
        let oldCap = Int(keyCapacity)
        let newCap = max(oldCap &* 2, 256)
        let byteSize = newCap &* MemoryLayout<_KeyFingerprint>.stride
        guard let mem = malloc(byteSize) else {
            fatalError("ReerJSON failed to grow keyEntries")
        }
        let newPtr = mem.assumingMemoryBound(to: _KeyFingerprint.self)
        memcpy(newPtr, keyEntries, Int(keyTop) &* MemoryLayout<_KeyFingerprint>.stride)
        if ownsKeyEntries {
            free(keyEntries)
        }
        keyEntries = newPtr
        keyCapacity = Int32(newCap)
        ownsKeyEntries = true
    }

    @inline(__always)
    private static func hashKeyBytes(_ ptr: UnsafePointer<UInt8>, len: Int) -> UInt64 {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        var i = 0
        while i < len {
            h ^= UInt64(ptr[i])
            h &*= 0x0000_0100_0000_01B3
            i &+= 1
        }
        return h ^ (h &>> 33)
    }

    @inline(never)
    private mutating func verifyAndInsertWideKey(
        scopeDepth: Int,
        meta: UnsafeMutablePointer<_ScopeMeta>,
        keyStart: Int,
        keyLen: Int
    ) throws {
        let count = Int(meta.pointee.keyCount)
        let needCap = max(128, (count &+ 2) &* 2)
        if wideTableOwnerDepth != scopeDepth || wideTableKeyStart != meta.pointee.keyStart || wideTable == nil {
            // Build fresh open-addressed table from existing keys in this scope
            var cap = 128
            while cap < needCap { cap &<<= 1 }
            if wideTable == nil || wideTableCap < cap {
                if let old = wideTable { free(old) }
                guard let mem = malloc(cap &* MemoryLayout<_WideKeyBucket>.stride) else {
                    fatalError("ReerJSON failed to allocate wide key table")
                }
                wideTable = mem.assumingMemoryBound(to: _WideKeyBucket.self)
                wideTableCap = cap
            }
            let tbl = wideTable!
            let mask = wideTableCap &- 1
            for i in 0..<wideTableCap {
                tbl[i].length = 0xFFFF_FFFF
            }
            let startIdx = Int(meta.pointee.keyStart)
            let endIdx = startIdx &+ count
            var j = startIdx
            while j < endIdx {
                let e = keyEntries[j]
                let eh = Self.hashKeyBytes(raw.buffer.advanced(by: Int(e.offset)), len: Int(e.length))
                var slot = Int(truncatingIfNeeded: eh) & mask
                while tbl[slot].length != 0xFFFF_FFFF {
                    slot = (slot &+ 1) & mask
                }
                tbl[slot] = _WideKeyBucket(hash: eh, offset: e.offset, length: e.length)
                j &+= 1
            }
            wideTableOwnerDepth = scopeDepth
            wideTableKeyStart = meta.pointee.keyStart
        } else if (count &+ 1) &* 2 > wideTableCap {
            // Rehash into larger table
            let oldTbl = wideTable!
            let oldCap = wideTableCap
            let newCap = oldCap &<< 1
            guard let mem = malloc(newCap &* MemoryLayout<_WideKeyBucket>.stride) else {
                fatalError("ReerJSON failed to grow wide key table")
            }
            let newTbl = mem.assumingMemoryBound(to: _WideKeyBucket.self)
            for i in 0..<newCap { newTbl[i].length = 0xFFFF_FFFF }
            let mask = newCap &- 1
            for i in 0..<oldCap where oldTbl[i].length != 0xFFFF_FFFF {
                let b = oldTbl[i]
                var slot = Int(truncatingIfNeeded: b.hash) & mask
                while newTbl[slot].length != 0xFFFF_FFFF {
                    slot = (slot &+ 1) & mask
                }
                newTbl[slot] = b
            }
            free(oldTbl)
            wideTable = newTbl
            wideTableCap = newCap
        }

        let tbl = wideTable!
        let mask = wideTableCap &- 1
        let h = Self.hashKeyBytes(raw.buffer.advanced(by: keyStart), len: keyLen)
        var slot = Int(truncatingIfNeeded: h) & mask
        while tbl[slot].length != 0xFFFF_FFFF {
            let b = tbl[slot]
            if b.hash == h && Int(b.length) == keyLen {
                if keyLen == 0 || memcmp(raw.buffer.advanced(by: Int(b.offset)), raw.buffer.advanced(by: keyStart), keyLen) == 0 {
                    needsFallback = true
                    throw _EncoderFallbackError.fallbackToDOM
                }
            }
            slot = (slot &+ 1) & mask
        }
        tbl[slot] = _WideKeyBucket(hash: h, offset: UInt32(keyStart), length: UInt32(keyLen))
    }

    @inline(__always)
    @discardableResult
    mutating func writeObjectKey(_ keyString: String, scopeDepth: Int) throws -> (offset: Int32, length: Int32) {
        if _slowPath(needsFallback || scopeDepth != currentDepth) {
            needsFallback = true
            throw _EncoderFallbackError.fallbackToDOM
        }
        let meta = scopes.advanced(by: scopeDepth)
        let leadingComma = meta.pointee.hasElements
        meta.pointee.hasElements = true

        let keyStart = raw.count &+ (leadingComma ? 2 : 1)
        raw.writeKeyElement(keyString, leadingComma: leadingComma)
        let keyLen = (raw.count &- 2) &- keyStart

        if _fastPath(meta.pointee.keyCount < _wideObjectThreshold) {
            // Fast 2-bit 64-bit bloom filter over the just-written UTF-8 bytes in L1 cache.
            let b = raw.buffer
            let b0: UInt = keyLen > 0 ? UInt(b[keyStart]) : 0
            let b1: UInt = keyLen > 0 ? UInt(b[keyStart &+ keyLen &- 1]) : 0
            let bMid: UInt = keyLen > 2 ? UInt(b[keyStart &+ (keyLen &>> 1)]) : b0
            let uLen = UInt(bitPattern: keyLen)
            let h1 = ((uLen &* 31) ^ (b0 &* 17) ^ b1) & 63
            let h2 = ((uLen &* 13) ^ (bMid &* 29) ^ (b1 &<< 3)) & 63
            let mask = (UInt64(1) &<< h1) | (UInt64(1) &<< h2)

            let prevBloom = meta.pointee.bloom
            if _slowPath((prevBloom & mask) == mask) {
                try verifyNotDuplicateKey(meta: meta, keyStart: keyStart, keyLen: keyLen)
            }
            meta.pointee.bloom = prevBloom | mask
        } else {
            try verifyAndInsertWideKey(scopeDepth: scopeDepth, meta: meta, keyStart: keyStart, keyLen: keyLen)
        }

        let top = Int(keyTop)
        if _slowPath(top >= Int(keyCapacity)) {
            growKeyEntries()
        }
        keyEntries[top] = _KeyFingerprint(offset: UInt32(keyStart), length: UInt32(keyLen))
        keyTop = Int32(top &+ 1)
        meta.pointee.keyCount &+= 1
        return (Int32(keyStart), Int32(keyLen))
    }

    @inline(never)
    private mutating func verifyNotDuplicateKey(
        meta: UnsafeMutablePointer<_ScopeMeta>,
        keyStart: Int,
        keyLen: Int
    ) throws {
        let startIdx = Int(meta.pointee.keyStart)
        let endIdx = startIdx &+ Int(meta.pointee.keyCount)
        var j = startIdx
        while j < endIdx {
            let entry = keyEntries[j]
            if Int(entry.length) == keyLen {
                if keyLen == 0 || memcmp(
                    raw.buffer.advanced(by: Int(entry.offset)),
                    raw.buffer.advanced(by: keyStart),
                    keyLen
                ) == 0 {
                    needsFallback = true
                    throw _EncoderFallbackError.fallbackToDOM
                }
            }
            j &+= 1
        }
    }

    @inline(__always)
    func convertedKey(_ key: some CodingKey) -> String {
        if _fastPath(useDefaultKeys) {
            return key.stringValue
        }
        return convertedKeySlow(key)
    }

    @inline(never)
    func convertedKeySlow(_ key: some CodingKey) -> String {
        switch optionsPtr.pointee.keyEncodingStrategy {
        case .useDefaultKeys:
            return key.stringValue
        case .convertToSnakeCase:
            return JSONEncoderImpl._convertToSnakeCase(key.stringValue)
        case .custom(let converter):
            return converter(buildCodingPath(appending: key)).stringValue
        @unknown default:
            return key.stringValue
        }
    }

    // MARK: - Core Value Encoding

    @inline(__always)
    mutating func encodeDouble(_ value: Double, additionalKey: (any CodingKey)? = nil) throws {
        if _fastPath(!value.isNaN && !value.isInfinite) {
            raw.writeFiniteDouble(value)
        } else {
            try encodeNonConformingFloat(value, additionalKey: additionalKey)
        }
    }

    @inline(__always)
    mutating func encodeFloat(_ value: Float, additionalKey: (any CodingKey)? = nil) throws {
        if _fastPath(!value.isNaN && !value.isInfinite) {
            raw.writeFiniteFloat(value)
        } else {
            try encodeNonConformingFloat(value, additionalKey: additionalKey)
        }
    }

    @inline(never)
    mutating func encodeNonConformingFloat<T: BinaryFloatingPoint>(_ value: T, additionalKey: (any CodingKey)?) throws {
        if case .convertToString(let posInf, let negInf, let nan) = optionsPtr.pointee.nonConformingFloatEncodingStrategy {
            switch value {
            case T.infinity: raw.writeString(posInf)
            case -T.infinity: raw.writeString(negInf)
            default: raw.writeString(nan)
            }
            return
        }
        throw EncodingError.invalidValue(value, .init(
            codingPath: buildCodingPath(appending: additionalKey),
            debugDescription: "Unable to encode \(T.self).\(value) directly in JSON."
        ))
    }

    @inline(__always)
    mutating func encodeValue<T: Encodable>(_ value: T) throws {
        try encodeValueWithPath(value, pathOffset: -2, pathLenOrIndex: 0, fallbackKey: nil)
    }

    @inline(__always)
    mutating func encodeKeyedValue<T: Encodable, K: CodingKey>(
        _ value: T,
        key: K,
        keyOffset: Int32,
        keyLen: Int32
    ) throws {
        // Fast scalar & high-frequency array intercepts (zero existential boxing!)
        if T.self == String.self { raw.writeString(value as! String); return }
        if T.self == Int.self { raw.writeInt64(Int64(value as! Int)); return }
        if T.self == Double.self {
            let d = value as! Double
            if _fastPath(!d.isNaN && !d.isInfinite) { raw.writeFiniteDouble(d) }
            else { try encodeNonConformingFloat(d, additionalKey: key) }
            return
        }
        if T.self == Bool.self { raw.writeBool(value as! Bool); return }
        if T.self == [Double].self || T.self == [[Double]].self || T.self == [[[Double]]].self
            || T.self == [String].self || T.self == [Int].self || T.self == [Bool].self
            || T.self == [Float].self || T.self == [Int64].self || T.self == [Int32].self
            || T.self == [UInt].self || T.self == [UInt64].self {
            try encodeFastArray(value, additionalKey: nil)
            return
        }
        if T.self == Date.self || T.self == Data.self || T.self == URL.self || T.self == Decimal.self {
            try encodeSpecialScalar(value, additionalKey: key)
            return
        }
        if T.self == [String: Int].self || T.self == [String: String].self || T.self == [String: Double].self
            || T.self == [String: Bool].self || T.self == [String: Int64].self
            || T.self == [String: [Int64]].self || T.self == [String: [Int]].self || T.self == [String: [String]].self {
            try encodeFastDict(value, additionalKey: key)
            return
        }
        #if compiler(>=6.0)
        if hasInt128 {
            if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *) {
                if T.self == Int128.self { encodeRawASCIIString(String(value as! Int128)); return }
                if T.self == UInt128.self { encodeRawASCIIString(String(value as! UInt128)); return }
            }
        }
        #endif
        if _slowPath(!useDefaultKeys), T.self is _DirectStringDictionaryEncodable.Type,
           let dict = value as? _DirectStringDictionaryEncodable {
            try withUnsafeMutablePointer(to: &self) { ptr in
                ptr.pointee.pushKey(key)
                defer { ptr.pointee.popPath() }
                try dict._encodeDirectStringDictionary(state: ptr)
            }
            return
        }

        if _fastPath(useDefaultKeys) {
            try encodeNestedEncodablePOD(value, pathOffset: keyOffset, pathLenOrIndex: keyLen)
        } else {
            try encodeNestedEncodableWithKey(value, key: key)
        }
    }

    @inline(__always)
    mutating func encodeUnkeyedValue<T: Encodable>(_ value: T, index: Int) throws {
        if T.self == String.self { raw.writeString(value as! String); return }
        if T.self == Int.self { raw.writeInt64(Int64(value as! Int)); return }
        if T.self == Double.self {
            let d = value as! Double
            if _fastPath(!d.isNaN && !d.isInfinite) { raw.writeFiniteDouble(d) }
            else { try encodeNonConformingFloat(d, additionalKey: _CodingKey(index: index)) }
            return
        }
        if T.self == Bool.self { raw.writeBool(value as! Bool); return }
        if T.self == [Double].self || T.self == [[Double]].self || T.self == [[[Double]]].self
            || T.self == [String].self || T.self == [Int].self || T.self == [Bool].self
            || T.self == [Float].self || T.self == [Int64].self || T.self == [Int32].self
            || T.self == [UInt].self || T.self == [UInt64].self {
            try encodeFastArray(value, additionalKey: nil)
            return
        }
        if T.self == Date.self || T.self == Data.self || T.self == URL.self || T.self == Decimal.self {
            try encodeSpecialScalar(value, additionalKey: _CodingKey(index: index))
            return
        }
        if T.self == [String: Int].self || T.self == [String: String].self || T.self == [String: Double].self
            || T.self == [String: Bool].self || T.self == [String: Int64].self
            || T.self == [String: [Int64]].self || T.self == [String: [Int]].self || T.self == [String: [String]].self {
            try encodeFastDict(value, additionalKey: _CodingKey(index: index))
            return
        }
        #if compiler(>=6.0)
        if hasInt128 {
            if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *) {
                if T.self == Int128.self { encodeRawASCIIString(String(value as! Int128)); return }
                if T.self == UInt128.self { encodeRawASCIIString(String(value as! UInt128)); return }
            }
        }
        #endif
        if _slowPath(!useDefaultKeys), T.self is _DirectStringDictionaryEncodable.Type,
           let dict = value as? _DirectStringDictionaryEncodable {
            try withUnsafeMutablePointer(to: &self) { ptr in
                ptr.pointee.pushIndex(index)
                defer { ptr.pointee.popPath() }
                try dict._encodeDirectStringDictionary(state: ptr)
            }
            return
        }

        if _fastPath(useDefaultKeys) {
            try encodeNestedEncodablePOD(value, pathOffset: -1, pathLenOrIndex: Int32(index))
        } else {
            try encodeNestedEncodableWithIndex(value, index: index)
        }
    }

    @inline(__always)
    mutating func encodeValueWithPath<T: Encodable>(
        _ value: T,
        pathOffset: Int32,
        pathLenOrIndex: Int32,
        fallbackKey: (any CodingKey)?
    ) throws {
        if T.self == String.self { raw.writeString(value as! String); return }
        if T.self == Int.self { raw.writeInt64(Int64(value as! Int)); return }
        if T.self == Double.self { try encodeDouble(value as! Double, additionalKey: fallbackKey); return }
        if T.self == Bool.self { raw.writeBool(value as! Bool); return }
        if T.self == [Double].self || T.self == [[Double]].self || T.self == [[[Double]]].self
            || T.self == [String].self || T.self == [Int].self || T.self == [Bool].self
            || T.self == [Float].self || T.self == [Int64].self || T.self == [Int32].self
            || T.self == [UInt].self || T.self == [UInt64].self {
            try encodeFastArray(value, additionalKey: fallbackKey)
            return
        }
        if T.self == Date.self || T.self == Data.self || T.self == URL.self || T.self == Decimal.self {
            try encodeSpecialScalar(value, additionalKey: fallbackKey)
            return
        }
        if T.self == [String: Int].self || T.self == [String: String].self || T.self == [String: Double].self
            || T.self == [String: Bool].self || T.self == [String: Int64].self
            || T.self == [String: [Int64]].self || T.self == [String: [Int]].self || T.self == [String: [String]].self {
            try encodeFastDict(value, additionalKey: fallbackKey)
            return
        }
        #if compiler(>=6.0)
        if hasInt128 {
            if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *) {
                if T.self == Int128.self { encodeRawASCIIString(String(value as! Int128)); return }
                if T.self == UInt128.self { encodeRawASCIIString(String(value as! UInt128)); return }
            }
        }
        #endif
        if _slowPath(!useDefaultKeys), T.self is _DirectStringDictionaryEncodable.Type,
           let dict = value as? _DirectStringDictionaryEncodable {
            try withUnsafeMutablePointer(to: &self) { ptr in
                if let key = fallbackKey { ptr.pointee.pushKey(key) }
                defer { if fallbackKey != nil { ptr.pointee.popPath() } }
                try dict._encodeDirectStringDictionary(state: ptr)
            }
            return
        }

        if _fastPath(useDefaultKeys) {
            try encodeNestedEncodablePOD(value, pathOffset: pathOffset, pathLenOrIndex: pathLenOrIndex)
        } else if let key = fallbackKey {
            try encodeNestedEncodableWithKey(value, key: key)
        } else {
            try encodeNestedEncodablePOD(value, pathOffset: -2, pathLenOrIndex: 0)
        }
    }

    @inline(never)
    private mutating func encodeFastArray<T: Encodable>(_ value: T, additionalKey: (any CodingKey)?) throws {
        if T.self == [Double].self { try encodeDoubleArray(value as! [Double], additionalKey: additionalKey); return }
        if T.self == [[Double]].self { try encodeDoubleArray2D(value as! [[Double]], additionalKey: additionalKey); return }
        if T.self == [[[Double]]].self { try encodeDoubleArray3D(value as! [[[Double]]], additionalKey: additionalKey); return }
        if T.self == [String].self { encodeStringArray(value as! [String]); return }
        if T.self == [Int].self { encodeIntArray(value as! [Int]); return }
        if T.self == [Bool].self { encodeBoolArray(value as! [Bool]); return }
        if T.self == [Float].self { try encodeFloatArray(value as! [Float], additionalKey: additionalKey); return }
        if T.self == [Int64].self { encodeInt64Array(value as! [Int64]); return }
        if T.self == [Int32].self { encodeSignedIntArray(value as! [Int32]); return }
        if T.self == [UInt].self { encodeUIntArray(value as! [UInt]); return }
        if T.self == [UInt64].self { encodeUInt64Array(value as! [UInt64]); return }
    }

    @inline(never)
    private mutating func encodeFastDict<T: Encodable>(_ value: T, additionalKey: (any CodingKey)?) throws {
        raw.writeByte(0x7B) // '{'
        var first = true
        if T.self == [String: Int].self {
            let dict = value as! [String: Int]
            raw.ensureCapacity(dict.count &* 12 &+ 2)
            for (k, v) in dict {
                raw.writeKeyElement(k, leadingComma: !first)
                first = false
                raw.writeInt64(Int64(v))
            }
        } else if T.self == [String: String].self {
            let dict = value as! [String: String]
            for (k, v) in dict {
                raw.writeKeyElement(k, leadingComma: !first)
                first = false
                raw.writeString(v)
            }
        } else if T.self == [String: Double].self {
            let dict = value as! [String: Double]
            for (k, v) in dict {
                raw.writeKeyElement(k, leadingComma: !first)
                first = false
                try encodeDouble(v, additionalKey: _CodingKey(stringValue: k))
            }
        } else if T.self == [String: Bool].self {
            let dict = value as! [String: Bool]
            for (k, v) in dict {
                raw.writeKeyElement(k, leadingComma: !first)
                first = false
                raw.writeBool(v)
            }
        } else if T.self == [String: Int64].self {
            let dict = value as! [String: Int64]
            raw.ensureCapacity(dict.count &* 12 &+ 2)
            for (k, v) in dict {
                raw.writeKeyElement(k, leadingComma: !first)
                first = false
                raw.writeInt64(v)
            }
        } else if T.self == [String: [Int64]].self {
            let dict = value as! [String: [Int64]]
            for (k, v) in dict {
                raw.writeKeyElement(k, leadingComma: !first)
                first = false
                encodeInt64Array(v)
            }
        } else if T.self == [String: [Int]].self {
            let dict = value as! [String: [Int]]
            for (k, v) in dict {
                raw.writeKeyElement(k, leadingComma: !first)
                first = false
                encodeIntArray(v)
            }
        } else if T.self == [String: [String]].self {
            let dict = value as! [String: [String]]
            for (k, v) in dict {
                raw.writeKeyElement(k, leadingComma: !first)
                first = false
                encodeStringArray(v)
            }
        }
        raw.writeByte(0x7D) // '}'
    }

    @inline(never)
    private mutating func encodeSpecialScalar<T: Encodable>(_ value: T, additionalKey: (any CodingKey)?) throws {
        if T.self == Date.self { try encodeDate(value as! Date, additionalKey: additionalKey); return }
        if T.self == Data.self { try encodeData(value as! Data, additionalKey: additionalKey); return }
        if T.self == URL.self { raw.writeString((value as! URL).absoluteString); return }
        if T.self == Decimal.self { encodeRawASCIIString((value as! Decimal).description); return }
    }

    /// Zero-existential, zero-ARC nested encoding path (used when `useDefaultKeys == true`).
    @inline(__always)
    mutating func encodeNestedEncodablePOD<T: Encodable>(
        _ value: T,
        pathOffset: Int32,
        pathLenOrIndex: Int32
    ) throws {
        let nextDepth = currentDepth &+ 1
        if _slowPath(nextDepth >= _maxDirectDepth) {
            needsFallback = true
            throw _EncoderFallbackError.fallbackToDOM
        }
        let savedDepth = currentDepth
        let savedKeyTop = keyTop
        currentDepth = nextDepth
        scopes[nextDepth] = _ScopeMeta(
            keyStart: keyTop,
            pathKeyOffset: pathOffset,
            pathKeyLenOrIndex: pathLenOrIndex
        )

        defer {
            if _slowPath(wideTableOwnerDepth == nextDepth) {
                wideTableOwnerDepth = -1
            }
            keyTop = savedKeyTop
            currentDepth = savedDepth
        }

        try withUnsafeMutablePointer(to: &self) { ptr in
            try value.encode(to: _DirectEncoder(state: ptr, scopeDepth: nextDepth))
        }

        if _slowPath(needsFallback) {
            throw _EncoderFallbackError.fallbackToDOM
        }

        let kind = scopes[nextDepth].kind
        if kind == _ScopeMeta.kindObject {
            raw.writeByte(0x7D) // '}'
        } else if kind == _ScopeMeta.kindArray {
            raw.writeByte(0x5D) // ']'
        } else if kind == _ScopeMeta.kindNone {
            raw.ensureCapacity(2)
            raw.buffer[raw.count] = 0x7B
            raw.buffer[raw.count &+ 1] = 0x7D
            raw.count &+= 2
        }
    }

    @inline(never)
    mutating func encodeNestedEncodableWithKey<T: Encodable>(_ value: T, key: any CodingKey) throws {
        pushKey(key)
        defer { popPath() }
        try encodeNestedEncodablePOD(value, pathOffset: -2, pathLenOrIndex: 0)
    }

    @inline(never)
    mutating func encodeNestedEncodableWithIndex<T: Encodable>(_ value: T, index: Int) throws {
        pushIndex(index)
        defer { popPath() }
        try encodeNestedEncodablePOD(value, pathOffset: -2, pathLenOrIndex: 0)
    }

    @inline(__always)
    mutating func encodeNestedEncodable<T: Encodable>(_ value: T, additionalKey: (any CodingKey)?) throws {
        if let key = additionalKey, !useDefaultKeys {
            try encodeNestedEncodableWithKey(value, key: key)
        } else {
            try encodeNestedEncodablePOD(value, pathOffset: -2, pathLenOrIndex: 0)
        }
    }

    @inline(__always)
    private mutating func encodeRawASCIIString(_ s: String) {
        var copy = s
        copy.withUTF8 { utf8 in
            let len = utf8.count
            raw.ensureCapacity(len)
            if let base = utf8.baseAddress {
                memcpy(raw.buffer.advanced(by: raw.count), base, len)
            }
            raw.count &+= len
        }
    }

    // MARK: - Bulk Array Direct Writers (Zero Container, Single Capacity Check)

    @inline(__always)
    private mutating func encodeDoubleArray(_ arr: [Double], additionalKey: (any CodingKey)?) throws {
        let n = arr.count
        if n == 0 {
            raw.ensureCapacity(2)
            raw.buffer[raw.count] = 0x5B; raw.buffer[raw.count &+ 1] = 0x5D
            raw.count &+= 2
            return
        }
        // Each finite Double is at most 25 bytes + 1 comma; reserve once for the whole array!
        raw.ensureCapacity(n &* 26 &+ 2)
        raw.buffer[raw.count] = 0x5B // '['
        raw.count &+= 1
        try arr.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let d0 = base[0]
            if _fastPath(!d0.isNaN && !d0.isInfinite) {
                raw.writeFiniteDoubleUnchecked(d0)
            } else {
                try encodeNonConformingFloat(d0, additionalKey: additionalKey)
            }
            var i = 1
            while i < n {
                raw.buffer[raw.count] = 0x2C // ','
                raw.count &+= 1
                let d = base[i]
                if _fastPath(!d.isNaN && !d.isInfinite) {
                    raw.writeFiniteDoubleUnchecked(d)
                } else {
                    try encodeNonConformingFloat(d, additionalKey: additionalKey)
                    raw.ensureCapacity((n &- i) &* 26 &+ 2)
                }
                i &+= 1
            }
        }
        raw.ensureCapacity(1)
        raw.buffer[raw.count] = 0x5D // ']'
        raw.count &+= 1
    }

    @inline(__always)
    private mutating func encodeDoubleArray2D(_ arr: [[Double]], additionalKey: (any CodingKey)?) throws {
        raw.writeByte(0x5B) // '['
        let n = arr.count
        if n > 0 {
            try encodeDoubleArray(arr[0], additionalKey: additionalKey)
            var i = 1
            while i < n {
                raw.writeByte(0x2C) // ','
                try encodeDoubleArray(arr[i], additionalKey: additionalKey)
                i &+= 1
            }
        }
        raw.writeByte(0x5D) // ']'
    }

    @inline(__always)
    private mutating func encodeDoubleArray3D(_ arr: [[[Double]]], additionalKey: (any CodingKey)?) throws {
        raw.writeByte(0x5B) // '['
        let n = arr.count
        if n > 0 {
            try encodeDoubleArray2D(arr[0], additionalKey: additionalKey)
            var i = 1
            while i < n {
                raw.writeByte(0x2C) // ','
                try encodeDoubleArray2D(arr[i], additionalKey: additionalKey)
                i &+= 1
            }
        }
        raw.writeByte(0x5D) // ']'
    }

    @inline(__always)
    private mutating func encodeFloatArray(_ arr: [Float], additionalKey: (any CodingKey)?) throws {
        raw.writeByte(0x5B)
        let n = arr.count
        if n > 0 {
            try encodeFloat(arr[0], additionalKey: additionalKey)
            var i = 1
            while i < n {
                raw.writeByte(0x2C)
                try encodeFloat(arr[i], additionalKey: additionalKey)
                i &+= 1
            }
        }
        raw.writeByte(0x5D)
    }

    @inline(__always)
    private mutating func encodeStringArray(_ arr: [String]) {
        raw.writeByte(0x5B)
        let n = arr.count
        if n > 0 {
            raw.writeString(arr[0])
            var i = 1
            while i < n {
                raw.writeByte(0x2C)
                raw.writeString(arr[i])
                i &+= 1
            }
        }
        raw.writeByte(0x5D)
    }

    @inline(__always)
    private mutating func encodeIntArray(_ arr: [Int]) {
        let n = arr.count
        if n == 0 {
            raw.ensureCapacity(2)
            raw.buffer[raw.count] = 0x5B; raw.buffer[raw.count &+ 1] = 0x5D
            raw.count &+= 2
            return
        }
        raw.ensureCapacity(n &* 22 &+ 2)
        raw.buffer[raw.count] = 0x5B
        raw.count &+= 1
        arr.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            raw.writeInt64(Int64(base[0]))
            var i = 1
            while i < n {
                raw.buffer[raw.count] = 0x2C
                raw.count &+= 1
                raw.writeInt64(Int64(base[i]))
                i &+= 1
            }
        }
        raw.buffer[raw.count] = 0x5D
        raw.count &+= 1
    }

    @inline(__always)
    private mutating func encodeInt64Array(_ arr: [Int64]) {
        let n = arr.count
        if n == 0 {
            raw.ensureCapacity(2)
            raw.buffer[raw.count] = 0x5B; raw.buffer[raw.count &+ 1] = 0x5D
            raw.count &+= 2
            return
        }
        raw.ensureCapacity(n &* 22 &+ 2)
        raw.buffer[raw.count] = 0x5B
        raw.count &+= 1
        arr.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            raw.writeInt64(base[0])
            var i = 1
            while i < n {
                raw.buffer[raw.count] = 0x2C
                raw.count &+= 1
                raw.writeInt64(base[i])
                i &+= 1
            }
        }
        raw.buffer[raw.count] = 0x5D
        raw.count &+= 1
    }

    @inline(__always)
    private mutating func encodeSignedIntArray<I: FixedWidthInteger & SignedInteger>(_ arr: [I]) {
        raw.writeByte(0x5B)
        let n = arr.count
        if n > 0 {
            raw.writeInt64(Int64(arr[0]))
            var i = 1
            while i < n {
                raw.writeByte(0x2C)
                raw.writeInt64(Int64(arr[i]))
                i &+= 1
            }
        }
        raw.writeByte(0x5D)
    }

    @inline(__always)
    private mutating func encodeUIntArray(_ arr: [UInt]) {
        raw.writeByte(0x5B)
        let n = arr.count
        if n > 0 {
            raw.writeUInt64(UInt64(arr[0]))
            var i = 1
            while i < n {
                raw.writeByte(0x2C)
                raw.writeUInt64(UInt64(arr[i]))
                i &+= 1
            }
        }
        raw.writeByte(0x5D)
    }

    @inline(__always)
    private mutating func encodeUInt64Array(_ arr: [UInt64]) {
        raw.writeByte(0x5B)
        let n = arr.count
        if n > 0 {
            raw.writeUInt64(arr[0])
            var i = 1
            while i < n {
                raw.writeByte(0x2C)
                raw.writeUInt64(arr[i])
                i &+= 1
            }
        }
        raw.writeByte(0x5D)
    }

    @inline(__always)
    private mutating func encodeBoolArray(_ arr: [Bool]) {
        let n = arr.count
        raw.ensureCapacity(n &* 6 &+ 2)
        raw.buffer[raw.count] = 0x5B
        raw.count &+= 1
        if n > 0 {
            raw.writeBool(arr[0])
            var i = 1
            while i < n {
                raw.buffer[raw.count] = 0x2C
                raw.count &+= 1
                raw.writeBool(arr[i])
                i &+= 1
            }
        }
        raw.buffer[raw.count] = 0x5D
        raw.count &+= 1
    }

    // MARK: - Date / Data Encoding

    private mutating func encodeDate(_ date: Date, additionalKey: (any CodingKey)?) throws {
        switch optionsPtr.pointee.dateEncodingStrategy {
        case .deferredToDate:
            try encodeNestedEncodable(date, additionalKey: additionalKey)
        case .secondsSince1970:
            try encodeDouble(date.timeIntervalSince1970, additionalKey: additionalKey)
        case .millisecondsSince1970:
            try encodeDouble(1000.0 * date.timeIntervalSince1970, additionalKey: additionalKey)
        case .iso8601:
            raw.writeISO8601Date(date)
        #if canImport(Darwin)
        case .formatted(let formatter):
            raw.writeString(formatter.string(from: date))
        #endif
        case .custom(let closure):
            let nextDepth = currentDepth &+ 1
            if _slowPath(nextDepth >= _maxDirectDepth) {
                needsFallback = true
                throw _EncoderFallbackError.fallbackToDOM
            }
            let savedDepth = currentDepth
            let savedKeyTop = keyTop
            currentDepth = nextDepth
            scopes[nextDepth] = _ScopeMeta(keyStart: keyTop)
            if let key = additionalKey { pushKey(key) }
            defer {
                if additionalKey != nil { popPath() }
                keyTop = savedKeyTop
                currentDepth = savedDepth
            }
            try withUnsafeMutablePointer(to: &self) { ptr in
                try closure(date, _DirectEncoder(state: ptr, scopeDepth: nextDepth))
            }
            if _slowPath(needsFallback) { throw _EncoderFallbackError.fallbackToDOM }
            let kind = scopes[nextDepth].kind
            if kind == _ScopeMeta.kindObject { raw.writeByte(0x7D) }
            else if kind == _ScopeMeta.kindArray { raw.writeByte(0x5D) }
            else if kind == _ScopeMeta.kindNone {
                raw.ensureCapacity(2)
                raw.buffer[raw.count] = 0x7B; raw.buffer[raw.count &+ 1] = 0x7D
                raw.count &+= 2
            }
        @unknown default:
            fatalError()
        }
    }

    private mutating func encodeData(_ data: Data, additionalKey: (any CodingKey)?) throws {
        switch optionsPtr.pointee.dataEncodingStrategy {
        case .deferredToData:
            try encodeNestedEncodable(data, additionalKey: additionalKey)
        case .base64:
            raw.writeBase64Data(data)
        case .custom(let closure):
            let nextDepth = currentDepth &+ 1
            if _slowPath(nextDepth >= _maxDirectDepth) {
                needsFallback = true
                throw _EncoderFallbackError.fallbackToDOM
            }
            let savedDepth = currentDepth
            let savedKeyTop = keyTop
            currentDepth = nextDepth
            scopes[nextDepth] = _ScopeMeta(keyStart: keyTop)
            if let key = additionalKey { pushKey(key) }
            defer {
                if additionalKey != nil { popPath() }
                keyTop = savedKeyTop
                currentDepth = savedDepth
            }
            try withUnsafeMutablePointer(to: &self) { ptr in
                try closure(data, _DirectEncoder(state: ptr, scopeDepth: nextDepth))
            }
            if _slowPath(needsFallback) { throw _EncoderFallbackError.fallbackToDOM }
            let kind = scopes[nextDepth].kind
            if kind == _ScopeMeta.kindObject { raw.writeByte(0x7D) }
            else if kind == _ScopeMeta.kindArray { raw.writeByte(0x5D) }
            else if kind == _ScopeMeta.kindNone {
                raw.ensureCapacity(2)
                raw.buffer[raw.count] = 0x7B; raw.buffer[raw.count &+ 1] = 0x7D
                raw.count &+= 2
            }
        @unknown default:
            fatalError()
        }
    }
}

// MARK: - _DirectEncoder (16 bytes: fits inline in `any Encoder` existential — zero heap, zero ARC)

private struct _DirectEncoder: Encoder {
    let state: UnsafeMutablePointer<_DirectEncodingState>
    let scopeDepth: Int

    var codingPath: [CodingKey] { state.pointee.buildCodingPath() }
    var userInfo: [CodingUserInfoKey: Any] { state.pointee.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        let kind = state.pointee.scopes[scopeDepth].kind
        if kind == _ScopeMeta.kindNone {
            state.pointee.scopes[scopeDepth].kind = _ScopeMeta.kindObject
            state.pointee.raw.writeByte(0x7B) // '{'
        } else if kind != _ScopeMeta.kindObject {
            // E.g. singleValueDictionaryAmendedByContainer or incompatible container switch -> fallback to DOM
            state.pointee.needsFallback = true
        }
        return KeyedEncodingContainer(_DirectKeyedEncodingContainer<Key>(state: state, scopeDepth: scopeDepth))
    }

    func unkeyedContainer() -> UnkeyedEncodingContainer {
        let kind = state.pointee.scopes[scopeDepth].kind
        if kind == _ScopeMeta.kindNone {
            state.pointee.scopes[scopeDepth].kind = _ScopeMeta.kindArray
            state.pointee.raw.writeByte(0x5B) // '['
        } else if kind != _ScopeMeta.kindArray {
            state.pointee.needsFallback = true
        }
        return _DirectUnkeyedEncodingContainer(state: state, scopeDepth: scopeDepth)
    }

    func singleValueContainer() -> SingleValueEncodingContainer {
        return _DirectSingleValueEncodingContainer(state: state, scopeDepth: scopeDepth)
    }
}

// MARK: - _DirectSingleValueEncodingContainer (16 bytes: inline in existential)

private struct _DirectSingleValueEncodingContainer: SingleValueEncodingContainer {
    let state: UnsafeMutablePointer<_DirectEncodingState>
    let scopeDepth: Int

    var codingPath: [CodingKey] { state.pointee.buildCodingPath() }

    @inline(__always)
    private func beginSingleValue() throws {
        if _slowPath(state.pointee.needsFallback || scopeDepth != state.pointee.currentDepth || state.pointee.scopes[scopeDepth].kind != _ScopeMeta.kindNone) {
            state.pointee.needsFallback = true
            throw _EncoderFallbackError.fallbackToDOM
        }
        state.pointee.scopes[scopeDepth].kind = _ScopeMeta.kindSingleValue
    }

    mutating func encodeNil() throws { try beginSingleValue(); state.pointee.raw.writeNull() }
    mutating func encode(_ value: Bool) throws { try beginSingleValue(); state.pointee.raw.writeBool(value) }
    mutating func encode(_ value: String) throws { try beginSingleValue(); state.pointee.raw.writeString(value) }
    mutating func encode(_ value: Double) throws { try beginSingleValue(); try state.pointee.encodeDouble(value) }
    mutating func encode(_ value: Float) throws { try beginSingleValue(); try state.pointee.encodeFloat(value) }
    mutating func encode(_ value: Int) throws { try beginSingleValue(); state.pointee.raw.writeInt64(Int64(value)) }
    mutating func encode(_ value: Int8) throws { try beginSingleValue(); state.pointee.raw.writeInt64(Int64(value)) }
    mutating func encode(_ value: Int16) throws { try beginSingleValue(); state.pointee.raw.writeInt64(Int64(value)) }
    mutating func encode(_ value: Int32) throws { try beginSingleValue(); state.pointee.raw.writeInt64(Int64(value)) }
    mutating func encode(_ value: Int64) throws { try beginSingleValue(); state.pointee.raw.writeInt64(value) }
    mutating func encode(_ value: UInt) throws { try beginSingleValue(); state.pointee.raw.writeUInt64(UInt64(value)) }
    mutating func encode(_ value: UInt8) throws { try beginSingleValue(); state.pointee.raw.writeUInt64(UInt64(value)) }
    mutating func encode(_ value: UInt16) throws { try beginSingleValue(); state.pointee.raw.writeUInt64(UInt64(value)) }
    mutating func encode(_ value: UInt32) throws { try beginSingleValue(); state.pointee.raw.writeUInt64(UInt64(value)) }
    mutating func encode(_ value: UInt64) throws { try beginSingleValue(); state.pointee.raw.writeUInt64(value) }

    #if compiler(>=6.0)
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    mutating func encode(_ value: Int128) throws {
        try beginSingleValue()
        var s = String(value)
        s.withUTF8 { utf8 in
            state.pointee.raw.ensureCapacity(utf8.count)
            if let base = utf8.baseAddress {
                memcpy(state.pointee.raw.buffer.advanced(by: state.pointee.raw.count), base, utf8.count)
            }
            state.pointee.raw.count &+= utf8.count
        }
    }
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    mutating func encode(_ value: UInt128) throws {
        try beginSingleValue()
        var s = String(value)
        s.withUTF8 { utf8 in
            state.pointee.raw.ensureCapacity(utf8.count)
            if let base = utf8.baseAddress {
                memcpy(state.pointee.raw.buffer.advanced(by: state.pointee.raw.count), base, utf8.count)
            }
            state.pointee.raw.count &+= utf8.count
        }
    }
    #endif

    mutating func encode<T: Encodable>(_ value: T) throws {
        try beginSingleValue()
        try state.pointee.encodeValue(value)
    }
}

// MARK: - _DirectKeyedEncodingContainer (16 bytes)

private struct _DirectKeyedEncodingContainer<K: CodingKey>: KeyedEncodingContainerProtocol {
    typealias Key = K
    let state: UnsafeMutablePointer<_DirectEncodingState>
    let scopeDepth: Int

    var codingPath: [CodingKey] { state.pointee.buildCodingPath() }

    @inline(__always)
    @discardableResult
    private func writeKey(_ key: Key) throws -> (offset: Int32, length: Int32) {
        if _fastPath(state.pointee.useDefaultKeys) {
            return try state.pointee.writeObjectKey(key.stringValue, scopeDepth: scopeDepth)
        } else {
            return try state.pointee.writeObjectKey(state.pointee.convertedKeySlow(key), scopeDepth: scopeDepth)
        }
    }

    @inline(__always) mutating func encodeNil(forKey key: Key) throws { try writeKey(key); state.pointee.raw.writeNull() }
    @inline(__always) mutating func encode(_ value: Bool, forKey key: Key) throws { try writeKey(key); state.pointee.raw.writeBool(value) }
    @inline(__always) mutating func encode(_ value: String, forKey key: Key) throws { try writeKey(key); state.pointee.raw.writeString(value) }
    @inline(__always) mutating func encode(_ value: Double, forKey key: Key) throws { try writeKey(key); try state.pointee.encodeDouble(value, additionalKey: key) }
    @inline(__always) mutating func encode(_ value: Float, forKey key: Key) throws { try writeKey(key); try state.pointee.encodeFloat(value, additionalKey: key) }
    @inline(__always) mutating func encode(_ value: Int, forKey key: Key) throws { try writeKey(key); state.pointee.raw.writeInt64(Int64(value)) }
    @inline(__always) mutating func encode(_ value: Int8, forKey key: Key) throws { try writeKey(key); state.pointee.raw.writeInt64(Int64(value)) }
    @inline(__always) mutating func encode(_ value: Int16, forKey key: Key) throws { try writeKey(key); state.pointee.raw.writeInt64(Int64(value)) }
    @inline(__always) mutating func encode(_ value: Int32, forKey key: Key) throws { try writeKey(key); state.pointee.raw.writeInt64(Int64(value)) }
    @inline(__always) mutating func encode(_ value: Int64, forKey key: Key) throws { try writeKey(key); state.pointee.raw.writeInt64(value) }
    @inline(__always) mutating func encode(_ value: UInt, forKey key: Key) throws { try writeKey(key); state.pointee.raw.writeUInt64(UInt64(value)) }
    @inline(__always) mutating func encode(_ value: UInt8, forKey key: Key) throws { try writeKey(key); state.pointee.raw.writeUInt64(UInt64(value)) }
    @inline(__always) mutating func encode(_ value: UInt16, forKey key: Key) throws { try writeKey(key); state.pointee.raw.writeUInt64(UInt64(value)) }
    @inline(__always) mutating func encode(_ value: UInt32, forKey key: Key) throws { try writeKey(key); state.pointee.raw.writeUInt64(UInt64(value)) }
    @inline(__always) mutating func encode(_ value: UInt64, forKey key: Key) throws { try writeKey(key); state.pointee.raw.writeUInt64(value) }

    @inline(__always) mutating func encodeIfPresent(_ value: Bool?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }
    @inline(__always) mutating func encodeIfPresent(_ value: String?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }
    @inline(__always) mutating func encodeIfPresent(_ value: Double?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }
    @inline(__always) mutating func encodeIfPresent(_ value: Float?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }
    @inline(__always) mutating func encodeIfPresent(_ value: Int?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }
    @inline(__always) mutating func encodeIfPresent(_ value: Int8?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }
    @inline(__always) mutating func encodeIfPresent(_ value: Int16?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }
    @inline(__always) mutating func encodeIfPresent(_ value: Int32?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }
    @inline(__always) mutating func encodeIfPresent(_ value: Int64?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }
    @inline(__always) mutating func encodeIfPresent(_ value: UInt?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }
    @inline(__always) mutating func encodeIfPresent(_ value: UInt8?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }
    @inline(__always) mutating func encodeIfPresent(_ value: UInt16?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }
    @inline(__always) mutating func encodeIfPresent(_ value: UInt32?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }
    @inline(__always) mutating func encodeIfPresent(_ value: UInt64?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }
    @inline(__always) mutating func encodeIfPresent<T: Encodable>(_ value: T?, forKey key: Key) throws { if let v = value { try encode(v, forKey: key) } }

    #if compiler(>=6.0)
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    mutating func encode(_ value: Int128, forKey key: Key) throws {
        try writeKey(key)
        var s = String(value)
        s.withUTF8 { utf8 in
            state.pointee.raw.ensureCapacity(utf8.count)
            if let base = utf8.baseAddress {
                memcpy(state.pointee.raw.buffer.advanced(by: state.pointee.raw.count), base, utf8.count)
            }
            state.pointee.raw.count &+= utf8.count
        }
    }
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    mutating func encode(_ value: UInt128, forKey key: Key) throws {
        try writeKey(key)
        var s = String(value)
        s.withUTF8 { utf8 in
            state.pointee.raw.ensureCapacity(utf8.count)
            if let base = utf8.baseAddress {
                memcpy(state.pointee.raw.buffer.advanced(by: state.pointee.raw.count), base, utf8.count)
            }
            state.pointee.raw.count &+= utf8.count
        }
    }
    #endif

    @inline(__always)
    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        let (off, len) = try writeKey(key)
        try state.pointee.encodeKeyedValue(value, key: key, keyOffset: off, keyLen: len)
    }

    // Nested / super containers can be interleaved or reopened in arbitrary order;
    // mark fallback so ReerJSONEncoder transparently replays on yyjson DOM.
    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        state.pointee.needsFallback = true
        return KeyedEncodingContainer(_FallbackKeyedEncodingContainer<NestedKey>(
            codingPath: state.pointee.buildCodingPath(appending: key),
            userInfo: state.pointee.userInfo
        ))
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> UnkeyedEncodingContainer {
        state.pointee.needsFallback = true
        return _FallbackUnkeyedEncodingContainer(
            codingPath: state.pointee.buildCodingPath(appending: key),
            userInfo: state.pointee.userInfo
        )
    }

    mutating func superEncoder() -> Encoder {
        state.pointee.needsFallback = true
        return _FallbackEncoder(
            codingPath: state.pointee.buildCodingPath(appending: _CodingKey.super),
            userInfo: state.pointee.userInfo
        )
    }

    mutating func superEncoder(forKey key: Key) -> Encoder {
        state.pointee.needsFallback = true
        return _FallbackEncoder(
            codingPath: state.pointee.buildCodingPath(appending: key),
            userInfo: state.pointee.userInfo
        )
    }
}

// MARK: - _DirectUnkeyedEncodingContainer (24 bytes: inline in existential)

private struct _DirectUnkeyedEncodingContainer: UnkeyedEncodingContainer {
    let state: UnsafeMutablePointer<_DirectEncodingState>
    let scopeDepth: Int
    var count: Int = 0

    var codingPath: [CodingKey] { state.pointee.buildCodingPath() }

    @inline(__always)
    private mutating func beginElement() throws {
        if _slowPath(state.pointee.needsFallback || scopeDepth != state.pointee.currentDepth) {
            state.pointee.needsFallback = true
            throw _EncoderFallbackError.fallbackToDOM
        }
        if state.pointee.scopes[scopeDepth].hasElements {
            state.pointee.raw.writeByte(0x2C) // ','
        } else {
            state.pointee.scopes[scopeDepth].hasElements = true
        }
        count &+= 1
    }

    @inline(__always) mutating func encodeNil() throws { try beginElement(); state.pointee.raw.writeNull() }
    @inline(__always) mutating func encode(_ value: Bool) throws { try beginElement(); state.pointee.raw.writeBool(value) }
    @inline(__always) mutating func encode(_ value: String) throws { try beginElement(); state.pointee.raw.writeString(value) }
    @inline(__always) mutating func encode(_ value: Double) throws { try beginElement(); try state.pointee.encodeDouble(value, additionalKey: _CodingKey(index: count &- 1)) }
    @inline(__always) mutating func encode(_ value: Float) throws { try beginElement(); try state.pointee.encodeFloat(value, additionalKey: _CodingKey(index: count &- 1)) }
    @inline(__always) mutating func encode(_ value: Int) throws { try beginElement(); state.pointee.raw.writeInt64(Int64(value)) }
    @inline(__always) mutating func encode(_ value: Int8) throws { try beginElement(); state.pointee.raw.writeInt64(Int64(value)) }
    @inline(__always) mutating func encode(_ value: Int16) throws { try beginElement(); state.pointee.raw.writeInt64(Int64(value)) }
    @inline(__always) mutating func encode(_ value: Int32) throws { try beginElement(); state.pointee.raw.writeInt64(Int64(value)) }
    @inline(__always) mutating func encode(_ value: Int64) throws { try beginElement(); state.pointee.raw.writeInt64(value) }
    @inline(__always) mutating func encode(_ value: UInt) throws { try beginElement(); state.pointee.raw.writeUInt64(UInt64(value)) }
    @inline(__always) mutating func encode(_ value: UInt8) throws { try beginElement(); state.pointee.raw.writeUInt64(UInt64(value)) }
    @inline(__always) mutating func encode(_ value: UInt16) throws { try beginElement(); state.pointee.raw.writeUInt64(UInt64(value)) }
    @inline(__always) mutating func encode(_ value: UInt32) throws { try beginElement(); state.pointee.raw.writeUInt64(UInt64(value)) }
    @inline(__always) mutating func encode(_ value: UInt64) throws { try beginElement(); state.pointee.raw.writeUInt64(value) }

    #if compiler(>=6.0)
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    mutating func encode(_ value: Int128) throws {
        try beginElement()
        var s = String(value)
        s.withUTF8 { utf8 in
            state.pointee.raw.ensureCapacity(utf8.count)
            if let base = utf8.baseAddress {
                memcpy(state.pointee.raw.buffer.advanced(by: state.pointee.raw.count), base, utf8.count)
            }
            state.pointee.raw.count &+= utf8.count
        }
    }
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
    mutating func encode(_ value: UInt128) throws {
        try beginElement()
        var s = String(value)
        s.withUTF8 { utf8 in
            state.pointee.raw.ensureCapacity(utf8.count)
            if let base = utf8.baseAddress {
                memcpy(state.pointee.raw.buffer.advanced(by: state.pointee.raw.count), base, utf8.count)
            }
            state.pointee.raw.count &+= utf8.count
        }
    }
    #endif

    @inline(__always)
    mutating func encode<T: Encodable>(_ value: T) throws {
        try beginElement()
        try state.pointee.encodeUnkeyedValue(value, index: count &- 1)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        state.pointee.needsFallback = true
        let idx = count
        count &+= 1
        return KeyedEncodingContainer(_FallbackKeyedEncodingContainer<NestedKey>(
            codingPath: state.pointee.buildCodingPath(appending: _CodingKey(index: idx)),
            userInfo: state.pointee.userInfo
        ))
    }

    mutating func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
        state.pointee.needsFallback = true
        let idx = count
        count &+= 1
        return _FallbackUnkeyedEncodingContainer(
            codingPath: state.pointee.buildCodingPath(appending: _CodingKey(index: idx)),
            userInfo: state.pointee.userInfo
        )
    }

    mutating func superEncoder() -> Encoder {
        state.pointee.needsFallback = true
        let idx = count
        count &+= 1
        return _FallbackEncoder(
            codingPath: state.pointee.buildCodingPath(appending: _CodingKey(index: idx)),
            userInfo: state.pointee.userInfo
        )
    }
}

// MARK: - Fallback Stub Containers (preserve exact codingPath before DOM replay)

private struct _FallbackEncoder: Encoder, SingleValueEncodingContainer {
    let codingPath: [CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        KeyedEncodingContainer(_FallbackKeyedEncodingContainer<Key>(codingPath: codingPath, userInfo: userInfo))
    }
    func unkeyedContainer() -> UnkeyedEncodingContainer {
        _FallbackUnkeyedEncodingContainer(codingPath: codingPath, userInfo: userInfo)
    }
    func singleValueContainer() -> SingleValueEncodingContainer { self }

    mutating func encodeNil() throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Bool) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: String) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Double) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Float) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int8) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int16) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int32) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int64) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt8) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt16) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt32) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt64) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode<T: Encodable>(_ value: T) throws { throw _EncoderFallbackError.fallbackToDOM }
}

private struct _FallbackKeyedEncodingContainer<K: CodingKey>: KeyedEncodingContainerProtocol {
    typealias Key = K
    let codingPath: [CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    mutating func encodeNil(forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Bool, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: String, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Double, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Float, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int8, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int16, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int32, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int64, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws { throw _EncoderFallbackError.fallbackToDOM }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        KeyedEncodingContainer(_FallbackKeyedEncodingContainer<NestedKey>(codingPath: codingPath + [key], userInfo: userInfo))
    }
    mutating func nestedUnkeyedContainer(forKey key: Key) -> UnkeyedEncodingContainer {
        _FallbackUnkeyedEncodingContainer(codingPath: codingPath + [key], userInfo: userInfo)
    }
    mutating func superEncoder() -> Encoder {
        _FallbackEncoder(codingPath: codingPath + [_CodingKey.super], userInfo: userInfo)
    }
    mutating func superEncoder(forKey key: Key) -> Encoder {
        _FallbackEncoder(codingPath: codingPath + [key], userInfo: userInfo)
    }
}

private struct _FallbackUnkeyedEncodingContainer: UnkeyedEncodingContainer {
    let codingPath: [CodingKey]
    let userInfo: [CodingUserInfoKey: Any]
    var count: Int = 0

    mutating func encodeNil() throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Bool) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: String) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Double) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Float) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int8) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int16) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int32) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: Int64) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt8) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt16) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt32) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode(_ value: UInt64) throws { throw _EncoderFallbackError.fallbackToDOM }
    mutating func encode<T: Encodable>(_ value: T) throws { throw _EncoderFallbackError.fallbackToDOM }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        let idx = count; count &+= 1
        return KeyedEncodingContainer(_FallbackKeyedEncodingContainer<NestedKey>(codingPath: codingPath + [_CodingKey(index: idx)], userInfo: userInfo))
    }
    mutating func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
        let idx = count; count &+= 1
        return _FallbackUnkeyedEncodingContainer(codingPath: codingPath + [_CodingKey(index: idx)], userInfo: userInfo)
    }
    mutating func superEncoder() -> Encoder {
        let idx = count; count &+= 1
        return _FallbackEncoder(codingPath: codingPath + [_CodingKey(index: idx)], userInfo: userInfo)
    }
}

// MARK: - Top-Level Entry Point

enum DirectJSONEncoder {
    @inline(__always)
    static func encode<T: Encodable>(
        _ value: T,
        options: ReerJSONEncoder.Options,
        escapeSlashes: Bool
    ) throws -> Data {
        var optionsCopy = options
        var overflowPath: [_EncodePathStep] = []
        return try withUnsafePointer(to: &optionsCopy) { optionsPtr in
            try withUnsafeMutablePointer(to: &overflowPath) { overflowPtr in
                try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 512) { rawStackBuf in
                    try withUnsafeTemporaryAllocation(of: _ScopeMeta.self, capacity: _maxDirectDepth) { scopeBuf in
                        try withUnsafeTemporaryAllocation(of: _KeyFingerprint.self, capacity: _inlineKeyCapacity) { keyBuf in
                            var state = _DirectEncodingState(
                                stackRawBuffer: rawStackBuf.baseAddress!,
                                stackRawCapacity: 512,
                                optionsPtr: optionsPtr,
                                escapeSlashes: escapeSlashes,
                                scopes: scopeBuf.baseAddress!,
                                keyEntries: keyBuf.baseAddress!,
                                keyCapacity: Int32(_inlineKeyCapacity),
                                overflowPathPtr: overflowPtr
                            )
                            defer { state.deallocate() }

                            try withUnsafeMutablePointer(to: &state) { ptr in
                                if T.self == Date.self || T.self == Data.self || T.self == URL.self || T.self == Decimal.self
                                    || T.self == [Double].self || T.self == [[Double]].self || T.self == [[[Double]]].self
                                    || T.self == [String].self || T.self == [Int].self || T.self == [Bool].self
                                    || T.self == [String: Int].self || T.self == [String: String].self
                                    || T.self == [String: Double].self || T.self == [String: Bool].self
                                    || T.self == [String: Int64].self || T.self == [String: [Int64]].self
                                    || T.self == [String: [Int]].self || T.self == [String: [String]].self
                                    || (!ptr.pointee.useDefaultKeys && T.self is _DirectStringDictionaryEncodable.Type) {
                                    ptr.pointee.scopes[0].kind = _ScopeMeta.kindSingleValue
                                    try ptr.pointee.encodeValue(value)
                                } else {
                                    try value.encode(to: _DirectEncoder(state: ptr, scopeDepth: 0))
                                }
                            }

                            if _slowPath(state.needsFallback) {
                                throw _EncoderFallbackError.fallbackToDOM
                            }

                            let rootKind = state.scopes[0].kind
                            if rootKind == _ScopeMeta.kindObject {
                                state.raw.writeByte(0x7D) // '}'
                            } else if rootKind == _ScopeMeta.kindArray {
                                state.raw.writeByte(0x5D) // ']'
                            } else if rootKind == _ScopeMeta.kindNone {
                                throw EncodingError.invalidValue(value, EncodingError.Context(
                                    codingPath: [],
                                    debugDescription: "Top-level \(T.self) did not encode any values."
                                ))
                            }

                            return state.raw.finishData()
                        }
                    }
                }
            }
        }
    }
}
