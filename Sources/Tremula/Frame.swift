import Foundation

/// Wire frame types defined by the Tremula protocol.
public enum FrameType: UInt8, Sendable, Equatable {
    case request = 1
    case response = 2
    case error = 3
    case push = 4
}

/// Wire frame flags defined by the Tremula protocol.
public struct FrameFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let none = FrameFlags([])
    public static let noReply = FrameFlags(rawValue: 0x01)
    public static let forwarded = FrameFlags(rawValue: 0x04)
    public static let endOfStream = FrameFlags(rawValue: 0x08)

    static let requestAllowed: FrameFlags = [.noReply, .forwarded]
    static let pushAllowed: FrameFlags = [.endOfStream]
}

/// An 8-byte header + CBOR payload wire frame.
public struct Frame: Sendable, Equatable {
    public static let protocolVersion: UInt8 = 1
    public static let headerSize = 8
    public static let maxPayloadLength: UInt32 = 67_108_864 // 64 MiB
    public static let connectionId: UInt16 = 0

    public var type: FrameType
    public var flags: FrameFlags
    public var id: UInt16
    public var payload: Data

    public init(type: FrameType, flags: FrameFlags = .none, id: UInt16, payload: Data) {
        self.type = type
        self.flags = flags
        self.id = id
        self.payload = payload
    }

    /// Validates frame invariants and encodes the 8-byte big-endian header + payload.
    public func encode() throws -> Data {
        var buffer = [UInt8]()
        buffer.reserveCapacity(Frame.headerSize + payload.count)
        try encode(into: &buffer)
        return Data(buffer)
    }

    public func encode(into buffer: inout [UInt8]) throws {
        try Frame.validate(type: type, flags: flags, id: id, payloadLength: payload.count)
        let length = UInt32(payload.count)
        buffer.append((Frame.protocolVersion << 4) | type.rawValue)
        buffer.append(flags.rawValue)
        buffer.append(UInt8((id >> 8) & 0xff))
        buffer.append(UInt8(id & 0xff))
        buffer.append(UInt8((length >> 24) & 0xff))
        buffer.append(UInt8((length >> 16) & 0xff))
        buffer.append(UInt8((length >> 8) & 0xff))
        buffer.append(UInt8(length & 0xff))
        buffer.append(contentsOf: payload)
    }

    /// Decodes and validates an 8-byte wire frame header.
    public static func decodeHeader(_ header: ArraySlice<UInt8>) throws -> (type: FrameType, flags: FrameFlags, id: UInt16, payloadLength: Int) {
        guard header.count == headerSize else {
            throw TremulaError.protocolError("Frame header must be \(headerSize) bytes, got \(header.count)")
        }
        let i = header.startIndex
        let byte0 = header[i]
        let version = byte0 >> 4
        guard version == protocolVersion else {
            throw TremulaError.protocolError("Unsupported wire protocol version: \(version)")
        }
        guard let type = FrameType(rawValue: byte0 & 0x0f) else {
            throw TremulaError.protocolError("Unknown frame type: \(byte0 & 0x0f)")
        }
        let flags = FrameFlags(rawValue: header[i + 1])
        let id = (UInt16(header[i + 2]) << 8) | UInt16(header[i + 3])
        var length: UInt32 = 0
        for b in header[(i + 4)..<(i + 8)] {
            length = (length << 8) | UInt32(b)
        }

        try validate(type: type, flags: flags, id: id, payloadLength: Int(length))
        return (type, flags, id, Int(length))
    }

    /// Decodes a single complete frame from raw bytes, rejecting truncated or trailing data.
    public static func decode(_ data: Data) throws -> Frame {
        let bytes = [UInt8](data)
        guard bytes.count >= headerSize else {
            throw TremulaError.protocolError("Frame truncated: only \(bytes.count) bytes")
        }
        let (type, flags, id, payloadLength) = try decodeHeader(bytes[0..<headerSize])
        let expectedTotal = headerSize + payloadLength
        guard bytes.count == expectedTotal else {
            throw TremulaError.protocolError("Frame size mismatch: expected \(expectedTotal) bytes, got \(bytes.count)")
        }
        let payload = Data(bytes[headerSize..<expectedTotal])
        return Frame(type: type, flags: flags, id: id, payload: payload)
    }

    static func validate(type: FrameType, flags: FrameFlags, id: UInt16, payloadLength: Int) throws {
        guard payloadLength >= 0 && UInt32(payloadLength) <= maxPayloadLength else {
            throw TremulaError.protocolError("Frame payload length \(payloadLength) exceeds maximum \(maxPayloadLength)")
        }
        switch type {
        case .request:
            let invalid = flags.subtracting(FrameFlags.requestAllowed)
            guard invalid.isEmpty else {
                throw TremulaError.protocolError("Invalid flags 0x\(String(invalid.rawValue, radix: 16)) for Request frame")
            }
            if flags.contains(.noReply) {
                guard id == connectionId else {
                    throw TremulaError.protocolError("NO_REPLY request must use id 0")
                }
            } else {
                guard id != connectionId else {
                    throw TremulaError.protocolError("Request without NO_REPLY must use non-zero id")
                }
            }
        case .response:
            guard flags.isEmpty else {
                throw TremulaError.protocolError("Invalid flags 0x\(String(flags.rawValue, radix: 16)) for Response frame")
            }
            guard id != connectionId else {
                throw TremulaError.protocolError("Response frame must use non-zero id")
            }
        case .error:
            guard flags.isEmpty else {
                throw TremulaError.protocolError("Invalid flags 0x\(String(flags.rawValue, radix: 16)) for Error frame")
            }
        case .push:
            let invalid = flags.subtracting(FrameFlags.pushAllowed)
            guard invalid.isEmpty else {
                throw TremulaError.protocolError("Invalid flags 0x\(String(invalid.rawValue, radix: 16)) for Push frame")
            }
            guard id != connectionId else {
                throw TremulaError.protocolError("Push frame must use non-zero id")
            }
        }
    }
}

/// A Tremula command request: `[op, path?, value?, opts?]` with trailing nulls omitted.
public struct TremulaRequest: Sendable, Equatable {
    public var op: String
    public var path: String?
    /// Pre-compiled binary path IR (`"PI"`) or prepared handle (`"PH"`).
    public var planBytes: Data?
    public var value: TremulaValue?
    public var opts: [String: TremulaValue]?

    public init(
        _ op: String,
        path: String? = nil,
        value: TremulaValue? = nil,
        opts: [String: TremulaValue]? = nil,
        planBytes: Data? = nil
    ) {
        self.op = op
        self.path = path
        self.value = value
        self.opts = opts
        self.planBytes = planBytes
    }

    public var hasPath: Bool {
        path != nil || planBytes != nil
    }

    /// Number of array elements left once trailing nulls are omitted.
    public var arity: Int {
        if opts != nil { return 4 }
        if let v = value, !v.isNull { return 3 }
        return hasPath ? 2 : 1
    }

    /// Converts the request envelope into a `TremulaValue.array` (used for nesting inside `batch`).
    public func toValue() -> TremulaValue {
        let count = arity
        var elements = [TremulaValue]()
        elements.reserveCapacity(count)
        elements.append(.string(op))
        if count > 1 {
            if let planBytes {
                elements.append(.bytes(planBytes))
            } else if let path {
                elements.append(.string(path))
            } else {
                elements.append(.null)
            }
        }
        if count > 2 {
            elements.append(value ?? .null)
        }
        if count > 3 {
            elements.append(opts.map { .map($0) } ?? .null)
        }
        return .array(elements)
    }

    /// Encodes this request directly into a CBOR payload.
    public func encodePayload() -> Data {
        var buffer = [UInt8]()
        buffer.reserveCapacity(64)
        encodePayload(into: &buffer)
        return Data(buffer)
    }

    public func encodePayload(into buffer: inout [UInt8]) {
        let count = arity
        CBOR.writeHead(major: 4, arg: UInt64(count), into: &buffer)
        CBOR.writeText(op, into: &buffer)
        if count > 1 {
            if let planBytes {
                CBOR.encode(.bytes(planBytes), into: &buffer)
            } else if let path {
                CBOR.writeText(path, into: &buffer)
            } else {
                CBOR.encode(.null, into: &buffer)
            }
        }
        if count > 2 {
            CBOR.encode(value ?? .null, into: &buffer)
        }
        if count > 3 {
            CBOR.encode(opts.map { .map($0) } ?? .null, into: &buffer)
        }
    }

    /// Decodes a request envelope from a `TremulaValue`.
    public static func fromValue(_ value: TremulaValue) throws -> TremulaRequest {
        guard case .array(let elements) = value, (1...4).contains(elements.count) else {
            throw TremulaError.protocolError("Request must be an array of 1 to 4 elements")
        }
        guard let op = elements[0].stringValue else {
            throw TremulaError.protocolError("Request op must be text")
        }
        var path: String?
        var planBytes: Data?
        if elements.count > 1 {
            switch elements[1] {
            case .null:
                break
            case .string(let s):
                path = s
            case .bytes(let b):
                planBytes = b
            default:
                throw TremulaError.protocolError("Request path must be text, bytes, or null")
            }
        }
        // A plain `nil` would be `.null` here.
        let val = elements.count > 2 && !elements[2].isNull ? elements[2] : TremulaValue?.none
        var opts: [String: TremulaValue]?
        if elements.count > 3 && !elements[3].isNull {
            guard case .map(let m) = elements[3] else {
                throw TremulaError.protocolError("Request opts must be a map or null")
            }
            opts = m
        }
        return TremulaRequest(op, path: path, value: val, opts: opts, planBytes: planBytes)
    }
}
