import Foundation

/// A dynamic value exchanged over the Tremula CBOR wire protocol.
public enum TremulaValue: Sendable, CustomStringConvertible {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case bytes(Data)
    case array([TremulaValue])
    case map([String: TremulaValue])
    case set([TremulaValue])
    case time(Date)

    // MARK: - Convenience Initializers

    public init(_ value: Bool) { self = .bool(value) }
    public init(_ value: Int) { self = .int(Int64(value)) }
    public init(_ value: Int64) { self = .int(value) }
    public init(_ value: Double) { self = .double(value) }
    public init(_ value: String) { self = .string(value) }
    public init(_ value: Data) { self = .bytes(value) }
    public init(_ value: Date) { self = .time(value) }
    public init(_ value: [TremulaValue]) { self = .array(value) }
    public init(_ value: [String: TremulaValue]) { self = .map(value) }

    public static func set(_ elements: Set<TremulaValue>) -> TremulaValue {
        .set(Array(elements))
    }

    // MARK: - Typed Getters

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    public var intValue: Int64? {
        if case .int(let v) = self { return v }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let v):
            return v
        case .int(let v):
            return Double(v)
        default:
            return nil
        }
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var bytesValue: Data? {
        if case .bytes(let v) = self { return v }
        return nil
    }

    public var arrayValue: [TremulaValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var mapValue: [String: TremulaValue]? {
        if case .map(let v) = self { return v }
        return nil
    }

    public var setValue: [TremulaValue]? {
        switch self {
        case .set(let v):
            return v
        case .array(let v):
            return v
        default:
            return nil
        }
    }

    public var timeValue: Date? {
        if case .time(let v) = self { return v }
        return nil
    }

    public subscript(key: String) -> TremulaValue? {
        guard case .map(let dict) = self else { return nil }
        return dict[key]
    }

    public subscript(index: Int) -> TremulaValue? {
        guard case .array(let arr) = self, index >= 0, index < arr.count else { return nil }
        return arr[index]
    }

    public var description: String {
        switch self {
        case .null:
            return "null"
        case .bool(let v):
            return v ? "true" : "false"
        case .int(let v):
            return String(v)
        case .double(let v):
            return String(v)
        case .string(let v):
            return "\"\(v)\""
        case .bytes(let v):
            return "bytes(\(v.count))"
        case .array(let v):
            return "[\(v.map(\.description).joined(separator: ", "))]"
        case .map(let v):
            let pairs = v.sorted { $0.key < $1.key }.map { "\"\($0.key)\": \($0.value.description)" }
            return "{\(pairs.joined(separator: ", "))}"
        case .set(let v):
            return "Set{\(v.map(\.description).joined(separator: ", "))}"
        case .time(let v):
            return "Time(\(CBOR.formatRFC3339UTC(v)))"
        }
    }
}

// MARK: - Equatable & Hashable

extension TremulaValue: Equatable, Hashable {
    public static func == (lhs: TremulaValue, rhs: TremulaValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null):
            return true
        case (.bool(let a), .bool(let b)):
            return a == b
        case (.int(let a), .int(let b)):
            return a == b
        case (.double(let a), .double(let b)):
            return a == b
        case (.string(let a), .string(let b)):
            return a == b
        case (.bytes(let a), .bytes(let b)):
            return a == b
        case (.array(let a), .array(let b)):
            return a == b
        case (.map(let a), .map(let b)):
            return a == b
        case (.set(let a), .set(let b)):
            return Set(a) == Set(b)
        case (.time(let a), .time(let b)):
            return a == b
        default:
            return false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .null:
            hasher.combine(0 as UInt8)
        case .bool(let v):
            hasher.combine(1 as UInt8)
            hasher.combine(v)
        case .int(let v):
            hasher.combine(2 as UInt8)
            hasher.combine(v)
        case .double(let v):
            hasher.combine(3 as UInt8)
            hasher.combine(v)
        case .string(let v):
            hasher.combine(4 as UInt8)
            hasher.combine(v)
        case .bytes(let v):
            hasher.combine(5 as UInt8)
            hasher.combine(v)
        case .array(let v):
            hasher.combine(6 as UInt8)
            hasher.combine(v)
        case .map(let v):
            hasher.combine(7 as UInt8)
            hasher.combine(v)
        case .set(let v):
            hasher.combine(8 as UInt8)
            hasher.combine(Set(v))
        case .time(let v):
            hasher.combine(9 as UInt8)
            hasher.combine(v)
        }
    }
}

// MARK: - Literal Conformances

extension TremulaValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) {
        self = .null
    }
}

extension TremulaValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) {
        self = .bool(value)
    }
}

extension TremulaValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int64) {
        self = .int(value)
    }
}

extension TremulaValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) {
        self = .double(value)
    }
}

extension TremulaValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) {
        self = .string(value)
    }
}

extension TremulaValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: TremulaValue...) {
        self = .array(elements)
    }
}

extension TremulaValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, TremulaValue)...) {
        var dict = [String: TremulaValue](minimumCapacity: elements.count)
        for (k, v) in elements {
            dict[k] = v
        }
        self = .map(dict)
    }
}
