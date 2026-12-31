import Foundation

/// Self-contained RFC 8949 CBOR encoder and decoder implementing Tremula's restricted profile.
public enum CBOR {
    public static let maxDepth = 1024
    public static let maxRequestDepth = 128

    private static let majorUint: UInt8 = 0
    private static let majorNegInt: UInt8 = 1
    private static let majorBytes: UInt8 = 2
    private static let majorText: UInt8 = 3
    private static let majorArray: UInt8 = 4
    private static let majorMap: UInt8 = 5
    private static let majorTag: UInt8 = 6
    private static let majorSimple: UInt8 = 7

    private static let tagDatetime: UInt64 = 0
    private static let tagEpoch: UInt64 = 1
    private static let tagSet: UInt64 = 258

    private static let simpleFalse: UInt8 = 0xf4
    private static let simpleTrue: UInt8 = 0xf5
    private static let simpleNull: UInt8 = 0xf6
    private static let simpleUndefined: UInt8 = 0xf7
    private static let simpleFloat16: UInt8 = 0xf9
    private static let simpleFloat32: UInt8 = 0xfa
    private static let simpleFloat64: UInt8 = 0xfb

    // MARK: - Encoding

    public static func encode(_ value: TremulaValue) -> Data {
        var buffer = [UInt8]()
        buffer.reserveCapacity(64)
        encode(value, into: &buffer)
        return Data(buffer)
    }

    public static func encode(_ value: TremulaValue, into buffer: inout [UInt8]) {
        switch value {
        case .null:
            buffer.append(simpleNull)
        case .bool(let b):
            buffer.append(b ? simpleTrue : simpleFalse)
        case .int(let v):
            if v >= 0 {
                writeHead(major: majorUint, arg: UInt64(v), into: &buffer)
            } else {
                writeHead(major: majorNegInt, arg: UInt64(bitPattern: ~v), into: &buffer)
            }
        case .double(let d):
            buffer.append(simpleFloat64)
            appendBigEndian(d.bitPattern, into: &buffer)
        case .bytes(let data):
            writeHead(major: majorBytes, arg: UInt64(data.count), into: &buffer)
            buffer.append(contentsOf: data)
        case .string(let s):
            writeText(s, into: &buffer)
        case .array(let items):
            writeHead(major: majorArray, arg: UInt64(items.count), into: &buffer)
            for item in items {
                encode(item, into: &buffer)
            }
        case .map(let dict):
            writeHead(major: majorMap, arg: UInt64(dict.count), into: &buffer)
            for (k, v) in dict {
                writeText(k, into: &buffer)
                encode(v, into: &buffer)
            }
        case .set(let items):
            writeHead(major: majorTag, arg: tagSet, into: &buffer)
            writeHead(major: majorArray, arg: UInt64(items.count), into: &buffer)
            for item in items {
                encode(item, into: &buffer)
            }
        case .time(let date):
            writeHead(major: majorTag, arg: tagDatetime, into: &buffer)
            writeText(formatRFC3339UTC(date), into: &buffer)
        }
    }

    /// Encodes a map preserving the exact entry order (used for deterministic error payloads and tests).
    public static func encodeOrderedMap(_ entries: [(String, TremulaValue)]) -> Data {
        var buffer = [UInt8]()
        buffer.reserveCapacity(64)
        encodeOrderedMap(entries, into: &buffer)
        return Data(buffer)
    }

    public static func encodeOrderedMap(_ entries: [(String, TremulaValue)], into buffer: inout [UInt8]) {
        writeHead(major: majorMap, arg: UInt64(entries.count), into: &buffer)
        for (k, v) in entries {
            writeText(k, into: &buffer)
            encode(v, into: &buffer)
        }
    }

    public static func encodeError(code: String, message: String) -> Data {
        encodeOrderedMap([("code", .string(code)), ("message", .string(message))])
    }

    static func writeHead(major: UInt8, arg: UInt64, into buffer: inout [UInt8]) {
        let prefix = major << 5
        if arg < 24 {
            buffer.append(prefix | UInt8(arg))
        } else if arg <= UInt64(UInt8.max) {
            buffer.append(prefix | 24)
            buffer.append(UInt8(arg))
        } else if arg <= UInt64(UInt16.max) {
            buffer.append(prefix | 25)
            appendBigEndian(UInt16(arg), into: &buffer)
        } else if arg <= UInt64(UInt32.max) {
            buffer.append(prefix | 26)
            appendBigEndian(UInt32(arg), into: &buffer)
        } else {
            buffer.append(prefix | 27)
            appendBigEndian(arg, into: &buffer)
        }
    }

    static func writeText(_ string: String, into buffer: inout [UInt8]) {
        let utf8 = string.utf8
        writeHead(major: majorText, arg: UInt64(utf8.count), into: &buffer)
        buffer.append(contentsOf: utf8)
    }

    private static func appendBigEndian(_ value: UInt16, into buffer: inout [UInt8]) {
        buffer.append(UInt8((value >> 8) & 0xff))
        buffer.append(UInt8(value & 0xff))
    }

    private static func appendBigEndian(_ value: UInt32, into buffer: inout [UInt8]) {
        buffer.append(UInt8((value >> 24) & 0xff))
        buffer.append(UInt8((value >> 16) & 0xff))
        buffer.append(UInt8((value >> 8) & 0xff))
        buffer.append(UInt8(value & 0xff))
    }

    private static func appendBigEndian(_ value: UInt64, into buffer: inout [UInt8]) {
        buffer.append(UInt8((value >> 56) & 0xff))
        buffer.append(UInt8((value >> 48) & 0xff))
        buffer.append(UInt8((value >> 40) & 0xff))
        buffer.append(UInt8((value >> 32) & 0xff))
        buffer.append(UInt8((value >> 24) & 0xff))
        buffer.append(UInt8((value >> 16) & 0xff))
        buffer.append(UInt8((value >> 8) & 0xff))
        buffer.append(UInt8(value & 0xff))
    }

    // MARK: - Decoding

    public static func decode(_ data: Data, maxDepth: Int = maxDepth) throws -> TremulaValue {
        let bytes = [UInt8](data)
        return try decode(bytes[...], maxDepth: maxDepth)
    }

    public static func decode(_ bytes: ArraySlice<UInt8>, maxDepth: Int = maxDepth) throws -> TremulaValue {
        var decoder = Decoder(bytes: bytes)
        let value = try decoder.readValue(depth: maxDepth)
        if decoder.remaining > 0 {
            throw TremulaError.protocolError("Trailing \(decoder.remaining) byte(s) after CBOR payload")
        }
        return value
    }

    public static func decodeError(_ data: Data) throws -> TremulaError {
        let value = try decode(data)
        guard case .map(let map) = value else {
            return .client(code: "ERR", detail: value.description)
        }
        let code = map["code"]?.stringValue ?? "ERR"
        let message = map["message"]?.stringValue ?? "Unknown error"
        return TremulaError.fromServer(code: code, message: message)
    }

    private struct Decoder {
        let bytes: ArraySlice<UInt8>
        var index: Int

        init(bytes: ArraySlice<UInt8>) {
            self.bytes = bytes
            self.index = bytes.startIndex
        }

        var remaining: Int {
            bytes.endIndex - index
        }

        mutating func readByte() throws -> UInt8 {
            guard index < bytes.endIndex else {
                throw TremulaError.protocolError("Unexpected end of CBOR payload")
            }
            let b = bytes[index]
            index += 1
            return b
        }

        mutating func readSlice(_ count: Int) throws -> ArraySlice<UInt8> {
            guard count >= 0, count <= remaining else {
                throw TremulaError.protocolError("Truncated CBOR payload: needed \(count) bytes, had \(remaining)")
            }
            let end = index + count
            let slice = bytes[index..<end]
            index = end
            return slice
        }

        mutating func readArg(_ additionalInfo: UInt8) throws -> UInt64 {
            if additionalInfo < 24 {
                return UInt64(additionalInfo)
            }
            switch additionalInfo {
            case 24:
                return UInt64(try readByte())
            case 25:
                let s = try readSlice(2)
                return (UInt64(s[s.startIndex]) << 8) | UInt64(s[s.startIndex + 1])
            case 26:
                let s = try readSlice(4)
                let i = s.startIndex
                return (UInt64(s[i]) << 24)
                    | (UInt64(s[i + 1]) << 16)
                    | (UInt64(s[i + 2]) << 8)
                    | UInt64(s[i + 3])
            case 27:
                let s = try readSlice(8)
                let i = s.startIndex
                return (UInt64(s[i]) << 56)
                    | (UInt64(s[i + 1]) << 48)
                    | (UInt64(s[i + 2]) << 40)
                    | (UInt64(s[i + 3]) << 32)
                    | (UInt64(s[i + 4]) << 24)
                    | (UInt64(s[i + 5]) << 16)
                    | (UInt64(s[i + 6]) << 8)
                    | UInt64(s[i + 7])
            case 31:
                throw TremulaError.protocolError("Indefinite-length CBOR items are not allowed")
            default:
                throw TremulaError.protocolError("Malformed CBOR additional info: \(additionalInfo)")
            }
        }

        mutating func readLength(_ additionalInfo: UInt8, minItemBytes: Int = 1) throws -> Int {
            let raw = try readArg(additionalInfo)
            guard raw <= UInt64(Int.max) else {
                throw TremulaError.protocolError("CBOR length exceeds platform Int range")
            }
            let count = Int(raw)
            if minItemBytes > 0 && count > remaining / minItemBytes {
                throw TremulaError.protocolError("CBOR length \(count) exceeds remaining bytes (\(remaining))")
            }
            return count
        }

        mutating func readTextString() throws -> String {
            let initial = try readByte()
            guard (initial >> 5) == CBOR.majorText else {
                throw TremulaError.protocolError("Expected CBOR text string")
            }
            let len = try readLength(initial & 0x1f)
            let slice = try readSlice(len)
            guard let text = String(bytes: slice, encoding: .utf8) else {
                throw TremulaError.protocolError("Invalid UTF-8 in CBOR text string")
            }
            return text
        }

        mutating func readValue(depth: Int) throws -> TremulaValue {
            let initial = try readByte()
            let major = initial >> 5
            let ai = initial & 0x1f

            switch major {
            case CBOR.majorUint:
                let arg = try readArg(ai)
                guard arg <= UInt64(Int64.max) else {
                    throw TremulaError.protocolError("CBOR integer overflows signed 64-bit integer")
                }
                return .int(Int64(arg))

            case CBOR.majorNegInt:
                let arg = try readArg(ai)
                guard arg <= UInt64(Int64.max) else {
                    throw TremulaError.protocolError("CBOR negative integer underflows signed 64-bit integer")
                }
                return .int(-1 &- Int64(bitPattern: arg))

            case CBOR.majorBytes:
                let len = try readLength(ai)
                let slice = try readSlice(len)
                return .bytes(Data(slice))

            case CBOR.majorText:
                let len = try readLength(ai)
                let slice = try readSlice(len)
                guard let text = String(bytes: slice, encoding: .utf8) else {
                    throw TremulaError.protocolError("Invalid UTF-8 in CBOR text string")
                }
                return .string(text)

            case CBOR.majorArray:
                guard depth > 0 else {
                    throw TremulaError.protocolError("CBOR payload is nested too deeply")
                }
                let count = try readLength(ai)
                var items = [TremulaValue]()
                items.reserveCapacity(min(count, 1024))
                for _ in 0..<count {
                    items.append(try readValue(depth: depth - 1))
                }
                return .array(items)

            case CBOR.majorMap:
                guard depth > 0 else {
                    throw TremulaError.protocolError("CBOR payload is nested too deeply")
                }
                let count = try readLength(ai, minItemBytes: 2)
                var map = [String: TremulaValue](minimumCapacity: min(count, 1024))
                for _ in 0..<count {
                    let key = try readTextString()
                    let val = try readValue(depth: depth - 1)
                    if map.updateValue(val, forKey: key) != nil {
                        throw TremulaError.protocolError("CBOR map has duplicate key: \(key)")
                    }
                }
                return .map(map)

            case CBOR.majorTag:
                let tag = try readArg(ai)
                switch tag {
                case CBOR.tagDatetime:
                    let str = try readTextString()
                    guard let date = CBOR.parseRFC3339(str) else {
                        throw TremulaError.protocolError("Invalid RFC 3339 datetime: \(str)")
                    }
                    return .time(date)

                case CBOR.tagEpoch:
                    guard depth > 0 else {
                        throw TremulaError.protocolError("CBOR payload is nested too deeply")
                    }
                    let epochVal = try readValue(depth: depth - 1)
                    switch epochVal {
                    case .int(let seconds):
                        return .time(Date(timeIntervalSince1970: Double(seconds)))
                    case .double(let seconds):
                        guard seconds.isFinite else {
                            throw TremulaError.protocolError("CBOR epoch time must be finite")
                        }
                        return .time(Date(timeIntervalSince1970: seconds))
                    default:
                        throw TremulaError.protocolError("CBOR epoch tag (1) requires a numeric value")
                    }

                case CBOR.tagSet:
                    guard depth > 0 else {
                        throw TremulaError.protocolError("CBOR payload is nested too deeply")
                    }
                    let inner = try readValue(depth: depth - 1)
                    guard case .array(let elements) = inner else {
                        throw TremulaError.protocolError("CBOR set tag (258) requires an array")
                    }
                    return .set(elements)

                default:
                    throw TremulaError.protocolError("Unsupported CBOR tag: \(tag)")
                }

            case CBOR.majorSimple:
                switch initial {
                case CBOR.simpleFalse:
                    return .bool(false)
                case CBOR.simpleTrue:
                    return .bool(true)
                case CBOR.simpleNull, CBOR.simpleUndefined:
                    return .null
                case CBOR.simpleFloat16:
                    let s = try readSlice(2)
                    let bits = (UInt16(s[s.startIndex]) << 8) | UInt16(s[s.startIndex + 1])
                    return .double(CBOR.decodeFloat16(bits))
                case CBOR.simpleFloat32:
                    let s = try readSlice(4)
                    let i = s.startIndex
                    let bits = (UInt32(s[i]) << 24)
                        | (UInt32(s[i + 1]) << 16)
                        | (UInt32(s[i + 2]) << 8)
                        | UInt32(s[i + 3])
                    return .double(Double(Float(bitPattern: bits)))
                case CBOR.simpleFloat64:
                    let s = try readSlice(8)
                    let i = s.startIndex
                    let bits = (UInt64(s[i]) << 56)
                        | (UInt64(s[i + 1]) << 48)
                        | (UInt64(s[i + 2]) << 40)
                        | (UInt64(s[i + 3]) << 32)
                        | (UInt64(s[i + 4]) << 24)
                        | (UInt64(s[i + 5]) << 16)
                        | (UInt64(s[i + 6]) << 8)
                        | UInt64(s[i + 7])
                    return .double(Double(bitPattern: bits))
                default:
                    throw TremulaError.protocolError(String(format: "Unsupported CBOR simple value: 0x%02x", initial))
                }

            default:
                throw TremulaError.protocolError("Invalid CBOR major type")
            }
        }
    }

    // MARK: - IEEE 754 Half-Precision Float Decoding

    static func decodeFloat16(_ bits: UInt16) -> Double {
        let sign = UInt64((bits >> 15) & 0x1)
        let exp = Int((bits >> 10) & 0x1f)
        let frac = UInt64(bits & 0x03ff)

        if exp == 0 {
            if frac == 0 {
                return Double(bitPattern: sign << 63)
            }
            // Subnormal half-precision value: (-1)^sign * 2^-14 * (frac / 1024)
            var m = frac
            var e: Int64 = -14
            while (m & 0x0400) == 0 {
                m <<= 1
                e -= 1
            }
            m &= 0x03ff
            let dExp = UInt64(e + 1023)
            let dFrac = m << 42
            return Double(bitPattern: (sign << 63) | (dExp << 52) | dFrac)
        }

        if exp == 31 {
            if frac == 0 {
                return sign == 0 ? .infinity : -.infinity
            }
            return .nan
        }

        let dExp = UInt64(exp - 15 + 1023)
        let dFrac = frac << 42
        return Double(bitPattern: (sign << 63) | (dExp << 52) | dFrac)
    }

    // MARK: - Pure-Swift RFC 3339 UTC Formatting & Parsing

    public static func formatRFC3339UTC(_ date: Date) -> String {
        let ti = date.timeIntervalSince1970
        let floored = floor(ti)
        var sec = Int64(floored)
        var nsec = Int64(((ti - floored) * 1_000_000_000.0).rounded())
        if nsec >= 1_000_000_000 {
            sec += 1
            nsec -= 1_000_000_000
        } else if nsec < 0 {
            sec -= 1
            nsec += 1_000_000_000
        }

        let days: Int64
        let rem: Int64
        if sec >= 0 {
            days = sec / 86_400
            rem = sec % 86_400
        } else {
            days = (sec - 86_399) / 86_400
            rem = sec - days * 86_400
        }

        let (year, month, day) = civilFromDays(days)
        let hour = rem / 3600
        let minute = (rem % 3600) / 60
        let second = rem % 60

        return "\(pad(year, width: 4))-\(pad(month, width: 2))-\(pad(day, width: 2))T\(pad(hour, width: 2)):\(pad(minute, width: 2)):\(pad(second, width: 2)).\(pad(nsec, width: 9))Z"
    }

    public static func parseRFC3339(_ string: String) -> Date? {
        let bytes = Array(string.utf8)
        guard bytes.count >= 20 else { return nil }

        func parseDigits(_ start: Int, _ count: Int) -> Int64? {
            guard start + count <= bytes.count else { return nil }
            var result: Int64 = 0
            for i in start..<(start + count) {
                let b = bytes[i]
                guard b >= 0x30 && b <= 0x39 else { return nil }
                result = result * 10 + Int64(b - 0x30)
            }
            return result
        }

        guard let year = parseDigits(0, 4),
              bytes[4] == 0x2d, // '-'
              let month = parseDigits(5, 2),
              bytes[7] == 0x2d, // '-'
              let day = parseDigits(8, 2),
              bytes[10] == 0x54 || bytes[10] == 0x74 || bytes[10] == 0x20, // 'T', 't', ' '
              let hour = parseDigits(11, 2),
              bytes[13] == 0x3a, // ':'
              let minute = parseDigits(14, 2),
              bytes[16] == 0x3a, // ':'
              let second = parseDigits(17, 2)
        else { return nil }

        guard (1...12).contains(month),
              (1...daysInMonth(year: year, month: month)).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...60).contains(second)
        else { return nil }

        var idx = 19
        var nanos: Int64 = 0
        if idx < bytes.count && bytes[idx] == 0x2e { // '.'
            idx += 1
            let fracStart = idx
            var scale: Int64 = 100_000_000
            while idx < bytes.count && bytes[idx] >= 0x30 && bytes[idx] <= 0x39 {
                if scale > 0 {
                    nanos += Int64(bytes[idx] - 0x30) * scale
                    scale /= 10
                }
                idx += 1
            }
            guard idx > fracStart else { return nil }
        }

        guard idx < bytes.count else { return nil }
        let tzOffsetSeconds: Int64
        if bytes[idx] == 0x5a || bytes[idx] == 0x7a { // 'Z' or 'z'
            guard idx + 1 == bytes.count else { return nil }
            tzOffsetSeconds = 0
        } else if bytes[idx] == 0x2b || bytes[idx] == 0x2d { // '+' or '-'
            let sign: Int64 = bytes[idx] == 0x2b ? 1 : -1
            guard idx + 6 == bytes.count,
                  let tzHour = parseDigits(idx + 1, 2),
                  bytes[idx + 3] == 0x3a, // ':'
                  let tzMin = parseDigits(idx + 4, 2),
                  (0...23).contains(tzHour),
                  (0...59).contains(tzMin)
            else { return nil }
            tzOffsetSeconds = sign * (tzHour * 3600 + tzMin * 60)
        } else {
            return nil
        }

        let days = daysFromCivil(year: year, month: month, day: day)
        let totalSeconds = days * 86_400 + hour * 3600 + minute * 60 + second - tzOffsetSeconds
        return Date(timeIntervalSince1970: Double(totalSeconds) + Double(nanos) / 1_000_000_000.0)
    }

    private static func civilFromDays(_ days: Int64) -> (Int64, Int64, Int64) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp + (mp < 10 ? 3 : -9)
        let year = y + (m <= 2 ? 1 : 0)
        return (year, m, d)
    }

    private static func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func daysInMonth(year: Int64, month: Int64) -> Int64 {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let leap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return leap ? 29 : 28
        default: return 0
        }
    }

    private static func pad(_ value: Int64, width: Int) -> String {
        let s = String(value)
        if s.count >= width { return s }
        return String(repeating: "0", count: width - s.count) + s
    }
}
