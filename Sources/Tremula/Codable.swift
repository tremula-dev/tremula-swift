import Foundation

/// Encodes any Swift `Encodable` value directly into a `TremulaValue` tree,
/// preserving native Tremula wire types (`Date` -> `.time`, `Data` -> `.bytes`,
/// `Set<T>` -> `.set`, `URL` -> `.string`, and `TremulaValue` pass-through).
public struct TremulaEncoder: Sendable {
    public var userInfo: [CodingUserInfoKey: any Sendable]

    public init(userInfo: [CodingUserInfoKey: any Sendable] = [:]) {
        self.userInfo = userInfo
    }

    public func encode<T: Encodable>(_ value: T) throws -> TremulaValue {
        let bridgedUserInfo: [CodingUserInfoKey: Any] = userInfo.mapValues { $0 as Any }
        let encoder = _TremulaEncoder(userInfo: bridgedUserInfo)
        return try encoder.box(value, codingPath: [])
    }
}

/// Decodes any Swift `Decodable` type directly from a `TremulaValue` tree,
/// natively supporting `.time` (and `.double`/`.int`/RFC 3339 `.string`) for `Date`,
/// `.bytes` for `Data`, `.set` (CBOR Tag 258) or `.array` for `Set<T>` and `[T]`,
/// `.string` for `URL` and `UUID`, and pass-through for `TremulaValue`.
public struct TremulaDecoder: Sendable {
    public var userInfo: [CodingUserInfoKey: any Sendable]

    public init(userInfo: [CodingUserInfoKey: any Sendable] = [:]) {
        self.userInfo = userInfo
    }

    public func decode<T: Decodable>(_ type: T.Type, from value: TremulaValue) throws -> T {
        let bridgedUserInfo: [CodingUserInfoKey: Any] = userInfo.mapValues { $0 as Any }
        let decoder = _TremulaDecoder(value: value, codingPath: [], userInfo: bridgedUserInfo)
        return try decoder.unbox(value, as: type, codingPath: [])
    }
}

// MARK: - TremulaValue: Codable

extension TremulaValue: Codable {
    public func encode(to encoder: any Encoder) throws {
        if let tremulaEncoder = encoder as? _TremulaEncoder {
            tremulaEncoder.box.content = .value(self)
            return
        }
        switch self {
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        case .bool(let v):
            var container = encoder.singleValueContainer()
            try container.encode(v)
        case .int(let v):
            var container = encoder.singleValueContainer()
            try container.encode(v)
        case .double(let v):
            var container = encoder.singleValueContainer()
            try container.encode(v)
        case .string(let v):
            var container = encoder.singleValueContainer()
            try container.encode(v)
        case .bytes(let v):
            var container = encoder.singleValueContainer()
            try container.encode(v)
        case .array(let items), .set(let items):
            var container = encoder.unkeyedContainer()
            for item in items {
                try container.encode(item)
            }
        case .map(let dict):
            var container = encoder.container(keyedBy: _TremulaCodingKey.self)
            for (k, v) in dict {
                try container.encode(v, forKey: _TremulaCodingKey(stringValue: k))
            }
        case .time(let date):
            var container = encoder.singleValueContainer()
            try container.encode(date)
        }
    }

    public init(from decoder: any Decoder) throws {
        if let tremulaDecoder = decoder as? _TremulaDecoder {
            self = tremulaDecoder.value
            return
        }
        if let container = try? decoder.singleValueContainer() {
            if container.decodeNil() {
                self = .null
                return
            }
            if let v = try? container.decode(Bool.self) {
                self = .bool(v)
                return
            }
            if let v = try? container.decode(Int64.self) {
                self = .int(v)
                return
            }
            if let v = try? container.decode(Double.self) {
                self = .double(v)
                return
            }
            if let v = try? container.decode(String.self) {
                self = .string(v)
                return
            }
        }
        if var unkeyed = try? decoder.unkeyedContainer() {
            var items = [TremulaValue]()
            while !unkeyed.isAtEnd {
                items.append(try unkeyed.decode(TremulaValue.self))
            }
            self = .array(items)
            return
        }
        if let keyed = try? decoder.container(keyedBy: _TremulaCodingKey.self) {
            var dict = [String: TremulaValue](minimumCapacity: keyed.allKeys.count)
            for key in keyed.allKeys {
                dict[key.stringValue] = try keyed.decode(TremulaValue.self, forKey: key)
            }
            self = .map(dict)
            return
        }
        throw DecodingError.dataCorrupted(
            DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "Unable to decode TremulaValue"
            )
        )
    }
}

// MARK: - Internal Coding Key & Set Marker

private struct _TremulaCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?

    init(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init(intValue: Int) {
        self.stringValue = "Index \(intValue)"
        self.intValue = intValue
    }

    static let `super` = _TremulaCodingKey(stringValue: "super")
}

private protocol _TremulaSetEncodable {
    func _tremulaEncodeSet(with encoder: _TremulaEncoder, codingPath: [any CodingKey]) throws -> TremulaValue
}

extension Set: _TremulaSetEncodable where Element: Encodable {
    fileprivate func _tremulaEncodeSet(with encoder: _TremulaEncoder, codingPath: [any CodingKey]) throws -> TremulaValue {
        var elements = [TremulaValue]()
        elements.reserveCapacity(count)
        for (idx, element) in enumerated() {
            let itemPath = codingPath + [_TremulaCodingKey(intValue: idx)]
            elements.append(try encoder.box(element, codingPath: itemPath))
        }
        return .set(elements)
    }
}

// MARK: - Encoding Implementation

private final class _EncodingMap {
    var storage: [String: _EncodingBox] = [:]
}

private final class _EncodingArray {
    var storage: [_EncodingBox] = []
}

private final class _EncodingBox {
    enum Content {
        case empty
        case value(TremulaValue)
        case map(_EncodingMap)
        case array(_EncodingArray)
    }

    var content: Content

    init(_ content: Content = .empty) {
        self.content = content
    }

    func ensureMap() -> _EncodingMap {
        if case .map(let map) = content {
            return map
        }
        let map = _EncodingMap()
        content = .map(map)
        return map
    }

    func ensureArray() -> _EncodingArray {
        if case .array(let array) = content {
            return array
        }
        let array = _EncodingArray()
        content = .array(array)
        return array
    }

    func materialize() -> TremulaValue {
        switch content {
        case .empty:
            return .null
        case .value(let v):
            return v
        case .map(let map):
            var result = [String: TremulaValue](minimumCapacity: map.storage.count)
            for (k, v) in map.storage {
                result[k] = v.materialize()
            }
            return .map(result)
        case .array(let array):
            return .array(array.storage.map { $0.materialize() })
        }
    }
}

private final class _TremulaEncoder: Encoder {
    var codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]
    let box: _EncodingBox

    init(
        box: _EncodingBox = _EncodingBox(),
        codingPath: [any CodingKey] = [],
        userInfo: [CodingUserInfoKey: Any]
    ) {
        self.box = box
        self.codingPath = codingPath
        self.userInfo = userInfo
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        let map = box.ensureMap()
        let container = _TremulaKeyedEncodingContainer<Key>(
            encoder: self,
            map: map,
            codingPath: codingPath
        )
        return KeyedEncodingContainer(container)
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        let array = box.ensureArray()
        return _TremulaUnkeyedEncodingContainer(
            encoder: self,
            array: array,
            codingPath: codingPath
        )
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        _TremulaSingleValueEncodingContainer(
            encoder: self,
            box: box,
            codingPath: codingPath
        )
    }

    func box<T: Encodable>(_ value: T, codingPath: [any CodingKey]) throws -> TremulaValue {
        if let raw = value as? TremulaValue {
            return raw
        }
        if let date = value as? Date {
            return .time(date)
        }
        if let data = value as? Data {
            return .bytes(data)
        }
        if let url = value as? URL {
            return .string(url.absoluteString)
        }
        if let setValue = value as? any _TremulaSetEncodable {
            return try setValue._tremulaEncodeSet(with: self, codingPath: codingPath)
        }

        let childBox = _EncodingBox()
        let childEncoder = _TremulaEncoder(
            box: childBox,
            codingPath: codingPath,
            userInfo: userInfo
        )
        try value.encode(to: childEncoder)
        return childBox.materialize()
    }

    func boxUnsigned<T: UnsignedInteger & FixedWidthInteger>(
        _ value: T,
        codingPath: [any CodingKey]
    ) throws -> TremulaValue {
        guard let signed = Int64(exactly: value) else {
            throw EncodingError.invalidValue(
                value,
                EncodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Unsigned integer \(value) exceeds Tremula Int64.max"
                )
            )
        }
        return .int(signed)
    }
}

private struct _TremulaKeyedEncodingContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let encoder: _TremulaEncoder
    let map: _EncodingMap
    var codingPath: [any CodingKey]

    private func path(for key: Key) -> [any CodingKey] {
        codingPath + [key]
    }

    private func set(_ value: TremulaValue, forKey key: Key) {
        map.storage[key.stringValue] = _EncodingBox(.value(value))
    }

    mutating func encodeNil(forKey key: Key) throws {
        set(.null, forKey: key)
    }

    mutating func encode(_ value: Bool, forKey key: Key) throws {
        set(.bool(value), forKey: key)
    }

    mutating func encode(_ value: String, forKey key: Key) throws {
        set(.string(value), forKey: key)
    }

    mutating func encode(_ value: Double, forKey key: Key) throws {
        set(.double(value), forKey: key)
    }

    mutating func encode(_ value: Float, forKey key: Key) throws {
        set(.double(Double(value)), forKey: key)
    }

    mutating func encode(_ value: Int, forKey key: Key) throws {
        set(.int(Int64(value)), forKey: key)
    }

    mutating func encode(_ value: Int8, forKey key: Key) throws {
        set(.int(Int64(value)), forKey: key)
    }

    mutating func encode(_ value: Int16, forKey key: Key) throws {
        set(.int(Int64(value)), forKey: key)
    }

    mutating func encode(_ value: Int32, forKey key: Key) throws {
        set(.int(Int64(value)), forKey: key)
    }

    mutating func encode(_ value: Int64, forKey key: Key) throws {
        set(.int(value), forKey: key)
    }

    mutating func encode(_ value: UInt, forKey key: Key) throws {
        set(try encoder.boxUnsigned(value, codingPath: path(for: key)), forKey: key)
    }

    mutating func encode(_ value: UInt8, forKey key: Key) throws {
        set(.int(Int64(value)), forKey: key)
    }

    mutating func encode(_ value: UInt16, forKey key: Key) throws {
        set(.int(Int64(value)), forKey: key)
    }

    mutating func encode(_ value: UInt32, forKey key: Key) throws {
        set(.int(Int64(value)), forKey: key)
    }

    mutating func encode(_ value: UInt64, forKey key: Key) throws {
        set(try encoder.boxUnsigned(value, codingPath: path(for: key)), forKey: key)
    }

    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        let encoded = try encoder.box(value, codingPath: path(for: key))
        set(encoded, forKey: key)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type,
        forKey key: Key
    ) -> KeyedEncodingContainer<NestedKey> {
        let childMap = _EncodingMap()
        map.storage[key.stringValue] = _EncodingBox(.map(childMap))
        let container = _TremulaKeyedEncodingContainer<NestedKey>(
            encoder: encoder,
            map: childMap,
            codingPath: path(for: key)
        )
        return KeyedEncodingContainer(container)
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        let childArray = _EncodingArray()
        map.storage[key.stringValue] = _EncodingBox(.array(childArray))
        return _TremulaUnkeyedEncodingContainer(
            encoder: encoder,
            array: childArray,
            codingPath: path(for: key)
        )
    }

    mutating func superEncoder() -> any Encoder {
        let childBox = _EncodingBox()
        map.storage[_TremulaCodingKey.super.stringValue] = childBox
        return _TremulaEncoder(
            box: childBox,
            codingPath: codingPath + [_TremulaCodingKey.super],
            userInfo: encoder.userInfo
        )
    }

    mutating func superEncoder(forKey key: Key) -> any Encoder {
        let childBox = _EncodingBox()
        map.storage[key.stringValue] = childBox
        return _TremulaEncoder(
            box: childBox,
            codingPath: path(for: key),
            userInfo: encoder.userInfo
        )
    }
}

private struct _TremulaUnkeyedEncodingContainer: UnkeyedEncodingContainer {
    let encoder: _TremulaEncoder
    let array: _EncodingArray
    var codingPath: [any CodingKey]

    var count: Int {
        array.storage.count
    }

    private func nextPath() -> [any CodingKey] {
        codingPath + [_TremulaCodingKey(intValue: count)]
    }

    private func append(_ value: TremulaValue) {
        array.storage.append(_EncodingBox(.value(value)))
    }

    mutating func encodeNil() throws {
        append(.null)
    }

    mutating func encode(_ value: Bool) throws {
        append(.bool(value))
    }

    mutating func encode(_ value: String) throws {
        append(.string(value))
    }

    mutating func encode(_ value: Double) throws {
        append(.double(value))
    }

    mutating func encode(_ value: Float) throws {
        append(.double(Double(value)))
    }

    mutating func encode(_ value: Int) throws {
        append(.int(Int64(value)))
    }

    mutating func encode(_ value: Int8) throws {
        append(.int(Int64(value)))
    }

    mutating func encode(_ value: Int16) throws {
        append(.int(Int64(value)))
    }

    mutating func encode(_ value: Int32) throws {
        append(.int(Int64(value)))
    }

    mutating func encode(_ value: Int64) throws {
        append(.int(value))
    }

    mutating func encode(_ value: UInt) throws {
        append(try encoder.boxUnsigned(value, codingPath: nextPath()))
    }

    mutating func encode(_ value: UInt8) throws {
        append(.int(Int64(value)))
    }

    mutating func encode(_ value: UInt16) throws {
        append(.int(Int64(value)))
    }

    mutating func encode(_ value: UInt32) throws {
        append(.int(Int64(value)))
    }

    mutating func encode(_ value: UInt64) throws {
        append(try encoder.boxUnsigned(value, codingPath: nextPath()))
    }

    mutating func encode<T: Encodable>(_ value: T) throws {
        let encoded = try encoder.box(value, codingPath: nextPath())
        append(encoded)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type
    ) -> KeyedEncodingContainer<NestedKey> {
        let childPath = nextPath()
        let childMap = _EncodingMap()
        array.storage.append(_EncodingBox(.map(childMap)))
        let container = _TremulaKeyedEncodingContainer<NestedKey>(
            encoder: encoder,
            map: childMap,
            codingPath: childPath
        )
        return KeyedEncodingContainer(container)
    }

    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
        let childPath = nextPath()
        let childArray = _EncodingArray()
        array.storage.append(_EncodingBox(.array(childArray)))
        return _TremulaUnkeyedEncodingContainer(
            encoder: encoder,
            array: childArray,
            codingPath: childPath
        )
    }

    mutating func superEncoder() -> any Encoder {
        let childPath = nextPath()
        let childBox = _EncodingBox()
        array.storage.append(childBox)
        return _TremulaEncoder(
            box: childBox,
            codingPath: childPath,
            userInfo: encoder.userInfo
        )
    }
}

private struct _TremulaSingleValueEncodingContainer: SingleValueEncodingContainer {
    let encoder: _TremulaEncoder
    let box: _EncodingBox
    var codingPath: [any CodingKey]

    mutating func encodeNil() throws {
        box.content = .value(.null)
    }

    mutating func encode(_ value: Bool) throws {
        box.content = .value(.bool(value))
    }

    mutating func encode(_ value: String) throws {
        box.content = .value(.string(value))
    }

    mutating func encode(_ value: Double) throws {
        box.content = .value(.double(value))
    }

    mutating func encode(_ value: Float) throws {
        box.content = .value(.double(Double(value)))
    }

    mutating func encode(_ value: Int) throws {
        box.content = .value(.int(Int64(value)))
    }

    mutating func encode(_ value: Int8) throws {
        box.content = .value(.int(Int64(value)))
    }

    mutating func encode(_ value: Int16) throws {
        box.content = .value(.int(Int64(value)))
    }

    mutating func encode(_ value: Int32) throws {
        box.content = .value(.int(Int64(value)))
    }

    mutating func encode(_ value: Int64) throws {
        box.content = .value(.int(value))
    }

    mutating func encode(_ value: UInt) throws {
        box.content = .value(try encoder.boxUnsigned(value, codingPath: codingPath))
    }

    mutating func encode(_ value: UInt8) throws {
        box.content = .value(.int(Int64(value)))
    }

    mutating func encode(_ value: UInt16) throws {
        box.content = .value(.int(Int64(value)))
    }

    mutating func encode(_ value: UInt32) throws {
        box.content = .value(.int(Int64(value)))
    }

    mutating func encode(_ value: UInt64) throws {
        box.content = .value(try encoder.boxUnsigned(value, codingPath: codingPath))
    }

    mutating func encode<T: Encodable>(_ value: T) throws {
        box.content = .value(try encoder.box(value, codingPath: codingPath))
    }
}

// MARK: - Decoding Implementation

private final class _TremulaDecoder: Decoder {
    let value: TremulaValue
    var codingPath: [any CodingKey]
    let userInfo: [CodingUserInfoKey: Any]

    init(
        value: TremulaValue,
        codingPath: [any CodingKey],
        userInfo: [CodingUserInfoKey: Any]
    ) {
        self.value = value
        self.codingPath = codingPath
        self.userInfo = userInfo
    }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        if value.isNull {
            throw DecodingError.valueNotFound(
                [String: Any].self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Cannot get keyed decoding container — found null value instead"
                )
            )
        }
        guard case .map(let map) = value else {
            throw DecodingError.typeMismatch(
                [String: Any].self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected map, got \(value)"
                )
            )
        }
        let container = _TremulaKeyedDecodingContainer<Key>(
            decoder: self,
            map: map,
            codingPath: codingPath
        )
        return KeyedDecodingContainer(container)
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        if value.isNull {
            throw DecodingError.valueNotFound(
                [Any].self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Cannot get unkeyed decoding container — found null value instead"
                )
            )
        }
        switch value {
        case .array(let items), .set(let items):
            return _TremulaUnkeyedDecodingContainer(
                decoder: self,
                items: items,
                codingPath: codingPath
            )
        default:
            throw DecodingError.typeMismatch(
                [Any].self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected array or set, got \(value)"
                )
            )
        }
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        _TremulaSingleValueDecodingContainer(
            decoder: self,
            value: value,
            codingPath: codingPath
        )
    }

    private func rejectNull(_ value: TremulaValue, expectedType: Any.Type, codingPath: [any CodingKey]) throws {
        if value.isNull {
            throw DecodingError.valueNotFound(
                expectedType,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected \(expectedType) value but found null instead"
                )
            )
        }
    }

    func unboxBool(_ value: TremulaValue, codingPath: [any CodingKey]) throws -> Bool {
        try rejectNull(value, expectedType: Bool.self, codingPath: codingPath)
        guard case .bool(let b) = value else {
            throw DecodingError.typeMismatch(
                Bool.self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected Bool, got \(value)"
                )
            )
        }
        return b
    }

    func unboxString(_ value: TremulaValue, codingPath: [any CodingKey]) throws -> String {
        try rejectNull(value, expectedType: String.self, codingPath: codingPath)
        guard case .string(let s) = value else {
            throw DecodingError.typeMismatch(
                String.self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected String, got \(value)"
                )
            )
        }
        return s
    }

    func unboxDouble(_ value: TremulaValue, codingPath: [any CodingKey]) throws -> Double {
        try rejectNull(value, expectedType: Double.self, codingPath: codingPath)
        switch value {
        case .double(let d):
            return d
        case .int(let i):
            return Double(i)
        default:
            throw DecodingError.typeMismatch(
                Double.self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected Double or Int, got \(value)"
                )
            )
        }
    }

    func unboxFloat(_ value: TremulaValue, codingPath: [any CodingKey]) throws -> Float {
        try rejectNull(value, expectedType: Float.self, codingPath: codingPath)
        let double = try unboxDouble(value, codingPath: codingPath)
        let float = Float(double)
        if double.isFinite && !float.isFinite {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Floating-point value \(double) does not fit in Float"
                )
            )
        }
        return float
    }

    func unboxInteger<T: FixedWidthInteger>(
        _ value: TremulaValue,
        as type: T.Type,
        codingPath: [any CodingKey]
    ) throws -> T {
        try rejectNull(value, expectedType: type, codingPath: codingPath)
        guard case .int(let raw) = value else {
            throw DecodingError.typeMismatch(
                type,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected integer for \(type), got \(value)"
                )
            )
        }
        guard let converted = T(exactly: raw) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Integer \(raw) does not fit in \(type)"
                )
            )
        }
        return converted
    }

    func unbox<T: Decodable>(
        _ value: TremulaValue,
        as type: T.Type,
        codingPath: [any CodingKey]
    ) throws -> T {
        if type == TremulaValue.self {
            return value as! T
        }
        if type == Date.self {
            return try unboxDate(value, codingPath: codingPath) as! T
        }
        if type == Data.self {
            return try unboxData(value, codingPath: codingPath) as! T
        }
        if type == URL.self {
            return try unboxURL(value, codingPath: codingPath) as! T
        }

        let childDecoder = _TremulaDecoder(
            value: value,
            codingPath: codingPath,
            userInfo: userInfo
        )
        return try T(from: childDecoder)
    }

    private func unboxDate(_ value: TremulaValue, codingPath: [any CodingKey]) throws -> Date {
        try rejectNull(value, expectedType: Date.self, codingPath: codingPath)
        switch value {
        case .time(let date):
            return date
        case .double(let epoch):
            guard epoch.isFinite else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: codingPath,
                        debugDescription: "Non-finite epoch value for Date"
                    )
                )
            }
            return Date(timeIntervalSince1970: epoch)
        case .int(let epoch):
            return Date(timeIntervalSince1970: Double(epoch))
        case .string(let text):
            guard let date = CBOR.parseRFC3339(text) else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: codingPath,
                        debugDescription: "Invalid RFC 3339 Date string: \(text)"
                    )
                )
            }
            return date
        default:
            throw DecodingError.typeMismatch(
                Date.self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected Date (.time, numeric epoch, or RFC 3339 string), got \(value)"
                )
            )
        }
    }

    private func unboxData(_ value: TremulaValue, codingPath: [any CodingKey]) throws -> Data {
        try rejectNull(value, expectedType: Data.self, codingPath: codingPath)
        guard case .bytes(let data) = value else {
            throw DecodingError.typeMismatch(
                Data.self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected Data (.bytes), got \(value)"
                )
            )
        }
        return data
    }

    private func unboxURL(_ value: TremulaValue, codingPath: [any CodingKey]) throws -> URL {
        try rejectNull(value, expectedType: URL.self, codingPath: codingPath)
        switch value {
        case .string(let s):
            guard let url = URL(string: s) else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: codingPath,
                        debugDescription: "Invalid URL string: \(s)"
                    )
                )
            }
            return url
        case .map:
            let childDecoder = _TremulaDecoder(value: value, codingPath: codingPath, userInfo: userInfo)
            return try URL(from: childDecoder)
        default:
            throw DecodingError.typeMismatch(
                URL.self,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "Expected URL string, got \(value)"
                )
            )
        }
    }
}

private struct _TremulaKeyedDecodingContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let decoder: _TremulaDecoder
    let map: [String: TremulaValue]
    var codingPath: [any CodingKey]

    var allKeys: [Key] {
        map.keys.compactMap { Key(stringValue: $0) }
    }

    func contains(_ key: Key) -> Bool {
        map[key.stringValue] != nil
    }

    private func path(for key: Key) -> [any CodingKey] {
        codingPath + [key]
    }

    private func requireValue(forKey key: Key) throws -> TremulaValue {
        guard let value = map[key.stringValue] else {
            throw DecodingError.keyNotFound(
                key,
                DecodingError.Context(
                    codingPath: codingPath,
                    debugDescription: "No value associated with key \"\(key.stringValue)\""
                )
            )
        }
        return value
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        guard let value = map[key.stringValue] else {
            return true
        }
        return value.isNull
    }

    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool {
        try decoder.unboxBool(try requireValue(forKey: key), codingPath: path(for: key))
    }

    func decode(_ type: String.Type, forKey key: Key) throws -> String {
        try decoder.unboxString(try requireValue(forKey: key), codingPath: path(for: key))
    }

    func decode(_ type: Double.Type, forKey key: Key) throws -> Double {
        try decoder.unboxDouble(try requireValue(forKey: key), codingPath: path(for: key))
    }

    func decode(_ type: Float.Type, forKey key: Key) throws -> Float {
        try decoder.unboxFloat(try requireValue(forKey: key), codingPath: path(for: key))
    }

    func decode(_ type: Int.Type, forKey key: Key) throws -> Int {
        try decoder.unboxInteger(try requireValue(forKey: key), as: Int.self, codingPath: path(for: key))
    }

    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 {
        try decoder.unboxInteger(try requireValue(forKey: key), as: Int8.self, codingPath: path(for: key))
    }

    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 {
        try decoder.unboxInteger(try requireValue(forKey: key), as: Int16.self, codingPath: path(for: key))
    }

    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 {
        try decoder.unboxInteger(try requireValue(forKey: key), as: Int32.self, codingPath: path(for: key))
    }

    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 {
        try decoder.unboxInteger(try requireValue(forKey: key), as: Int64.self, codingPath: path(for: key))
    }

    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt {
        try decoder.unboxInteger(try requireValue(forKey: key), as: UInt.self, codingPath: path(for: key))
    }

    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 {
        try decoder.unboxInteger(try requireValue(forKey: key), as: UInt8.self, codingPath: path(for: key))
    }

    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 {
        try decoder.unboxInteger(try requireValue(forKey: key), as: UInt16.self, codingPath: path(for: key))
    }

    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 {
        try decoder.unboxInteger(try requireValue(forKey: key), as: UInt32.self, codingPath: path(for: key))
    }

    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 {
        try decoder.unboxInteger(try requireValue(forKey: key), as: UInt64.self, codingPath: path(for: key))
    }

    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
        let entry = try requireValue(forKey: key)
        return try decoder.unbox(entry, as: type, codingPath: path(for: key))
    }

    func decodeIfPresent<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
        guard let entry = map[key.stringValue], !entry.isNull else {
            return nil
        }
        return try decoder.unbox(entry, as: type, codingPath: path(for: key))
    }

    func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type,
        forKey key: Key
    ) throws -> KeyedDecodingContainer<NestedKey> {
        let entry = try requireValue(forKey: key)
        let childDecoder = _TremulaDecoder(
            value: entry,
            codingPath: path(for: key),
            userInfo: decoder.userInfo
        )
        return try childDecoder.container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
        let entry = try requireValue(forKey: key)
        let childDecoder = _TremulaDecoder(
            value: entry,
            codingPath: path(for: key),
            userInfo: decoder.userInfo
        )
        return try childDecoder.unkeyedContainer()
    }

    func superDecoder() throws -> any Decoder {
        let entry = map[_TremulaCodingKey.super.stringValue] ?? .null
        return _TremulaDecoder(
            value: entry,
            codingPath: codingPath + [_TremulaCodingKey.super],
            userInfo: decoder.userInfo
        )
    }

    func superDecoder(forKey key: Key) throws -> any Decoder {
        let entry = map[key.stringValue] ?? .null
        return _TremulaDecoder(
            value: entry,
            codingPath: path(for: key),
            userInfo: decoder.userInfo
        )
    }
}

private struct _TremulaUnkeyedDecodingContainer: UnkeyedDecodingContainer {
    let decoder: _TremulaDecoder
    let items: [TremulaValue]
    var codingPath: [any CodingKey]
    var currentIndex: Int = 0

    var count: Int? {
        items.count
    }

    var isAtEnd: Bool {
        currentIndex >= items.count
    }

    private func currentPath() -> [any CodingKey] {
        codingPath + [_TremulaCodingKey(intValue: currentIndex)]
    }

    private func requireCurrent(expectedType: Any.Type) throws -> TremulaValue {
        guard !isAtEnd else {
            throw DecodingError.valueNotFound(
                expectedType,
                DecodingError.Context(
                    codingPath: currentPath(),
                    debugDescription: "Unkeyed container is at end"
                )
            )
        }
        return items[currentIndex]
    }

    mutating func decodeNil() throws -> Bool {
        let current = try requireCurrent(expectedType: Any?.self)
        if current.isNull {
            currentIndex += 1
            return true
        }
        return false
    }

    mutating func decode(_ type: Bool.Type) throws -> Bool {
        let v = try decoder.unboxBool(try requireCurrent(expectedType: type), codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func decode(_ type: String.Type) throws -> String {
        let v = try decoder.unboxString(try requireCurrent(expectedType: type), codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func decode(_ type: Double.Type) throws -> Double {
        let v = try decoder.unboxDouble(try requireCurrent(expectedType: type), codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func decode(_ type: Float.Type) throws -> Float {
        let v = try decoder.unboxFloat(try requireCurrent(expectedType: type), codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func decode(_ type: Int.Type) throws -> Int {
        let v = try decoder.unboxInteger(try requireCurrent(expectedType: type), as: Int.self, codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func decode(_ type: Int8.Type) throws -> Int8 {
        let v = try decoder.unboxInteger(try requireCurrent(expectedType: type), as: Int8.self, codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func decode(_ type: Int16.Type) throws -> Int16 {
        let v = try decoder.unboxInteger(try requireCurrent(expectedType: type), as: Int16.self, codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func decode(_ type: Int32.Type) throws -> Int32 {
        let v = try decoder.unboxInteger(try requireCurrent(expectedType: type), as: Int32.self, codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func decode(_ type: Int64.Type) throws -> Int64 {
        let v = try decoder.unboxInteger(try requireCurrent(expectedType: type), as: Int64.self, codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func decode(_ type: UInt.Type) throws -> UInt {
        let v = try decoder.unboxInteger(try requireCurrent(expectedType: type), as: UInt.self, codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func decode(_ type: UInt8.Type) throws -> UInt8 {
        let v = try decoder.unboxInteger(try requireCurrent(expectedType: type), as: UInt8.self, codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func decode(_ type: UInt16.Type) throws -> UInt16 {
        let v = try decoder.unboxInteger(try requireCurrent(expectedType: type), as: UInt16.self, codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func decode(_ type: UInt32.Type) throws -> UInt32 {
        let v = try decoder.unboxInteger(try requireCurrent(expectedType: type), as: UInt32.self, codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func decode(_ type: UInt64.Type) throws -> UInt64 {
        let v = try decoder.unboxInteger(try requireCurrent(expectedType: type), as: UInt64.self, codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let v = try decoder.unbox(try requireCurrent(expectedType: type), as: type, codingPath: currentPath())
        currentIndex += 1
        return v
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy type: NestedKey.Type
    ) throws -> KeyedDecodingContainer<NestedKey> {
        let entry = try requireCurrent(expectedType: [String: Any].self)
        let childPath = currentPath()
        let childDecoder = _TremulaDecoder(
            value: entry,
            codingPath: childPath,
            userInfo: decoder.userInfo
        )
        let container = try childDecoder.container(keyedBy: type)
        currentIndex += 1
        return container
    }

    mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
        let entry = try requireCurrent(expectedType: [Any].self)
        let childPath = currentPath()
        let childDecoder = _TremulaDecoder(
            value: entry,
            codingPath: childPath,
            userInfo: decoder.userInfo
        )
        let container = try childDecoder.unkeyedContainer()
        currentIndex += 1
        return container
    }

    mutating func superDecoder() throws -> any Decoder {
        let entry = try requireCurrent(expectedType: Any.self)
        let childPath = currentPath()
        currentIndex += 1
        return _TremulaDecoder(
            value: entry,
            codingPath: childPath,
            userInfo: decoder.userInfo
        )
    }
}

private struct _TremulaSingleValueDecodingContainer: SingleValueDecodingContainer {
    let decoder: _TremulaDecoder
    let value: TremulaValue
    var codingPath: [any CodingKey]

    func decodeNil() -> Bool {
        value.isNull
    }

    func decode(_ type: Bool.Type) throws -> Bool {
        try decoder.unboxBool(value, codingPath: codingPath)
    }

    func decode(_ type: String.Type) throws -> String {
        try decoder.unboxString(value, codingPath: codingPath)
    }

    func decode(_ type: Double.Type) throws -> Double {
        try decoder.unboxDouble(value, codingPath: codingPath)
    }

    func decode(_ type: Float.Type) throws -> Float {
        try decoder.unboxFloat(value, codingPath: codingPath)
    }

    func decode(_ type: Int.Type) throws -> Int {
        try decoder.unboxInteger(value, as: Int.self, codingPath: codingPath)
    }

    func decode(_ type: Int8.Type) throws -> Int8 {
        try decoder.unboxInteger(value, as: Int8.self, codingPath: codingPath)
    }

    func decode(_ type: Int16.Type) throws -> Int16 {
        try decoder.unboxInteger(value, as: Int16.self, codingPath: codingPath)
    }

    func decode(_ type: Int32.Type) throws -> Int32 {
        try decoder.unboxInteger(value, as: Int32.self, codingPath: codingPath)
    }

    func decode(_ type: Int64.Type) throws -> Int64 {
        try decoder.unboxInteger(value, as: Int64.self, codingPath: codingPath)
    }

    func decode(_ type: UInt.Type) throws -> UInt {
        try decoder.unboxInteger(value, as: UInt.self, codingPath: codingPath)
    }

    func decode(_ type: UInt8.Type) throws -> UInt8 {
        try decoder.unboxInteger(value, as: UInt8.self, codingPath: codingPath)
    }

    func decode(_ type: UInt16.Type) throws -> UInt16 {
        try decoder.unboxInteger(value, as: UInt16.self, codingPath: codingPath)
    }

    func decode(_ type: UInt32.Type) throws -> UInt32 {
        try decoder.unboxInteger(value, as: UInt32.self, codingPath: codingPath)
    }

    func decode(_ type: UInt64.Type) throws -> UInt64 {
        try decoder.unboxInteger(value, as: UInt64.self, codingPath: codingPath)
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try decoder.unbox(value, as: type, codingPath: codingPath)
    }
}
