import Foundation
import XCTest
@testable import Tremula

final class ProtocolUnitTests: XCTestCase {
    // MARK: - Hex Helpers

    private func dataFromHex(_ hex: String) -> Data {
        let cleaned = hex.filter { !$0.isWhitespace }
        XCTAssertEqual(cleaned.count % 2, 0, "Hex string must have even length")
        var bytes = [UInt8]()
        bytes.reserveCapacity(cleaned.count / 2)
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            let byte = UInt8(cleaned[idx..<next], radix: 16)!
            bytes.append(byte)
            idx = next
        }
        return Data(bytes)
    }

    private func hexFromData(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - All 14 Official Wire Protocol Hex Test Vectors

    func testOfficialVector01_RequestPing() throws {
        let raw = dataFromHex("11 00 0001 00000006 816470696e67")
        let frame = try Frame.decode(raw)
        XCTAssertEqual(frame.type, .request)
        XCTAssertEqual(frame.flags, .none)
        XCTAssertEqual(frame.id, 1)
        let decoded = try CBOR.decode(frame.payload)
        XCTAssertEqual(decoded, .array([.string("ping")]))

        let req = TremulaRequest("ping")
        let encoded = try Frame(type: .request, flags: .none, id: 1, payload: req.encodePayload()).encode()
        XCTAssertEqual(hexFromData(encoded), hexFromData(raw))
    }

    func testOfficialVector02_ResponsePong() throws {
        let raw = dataFromHex("12 00 0001 00000005 64706f6e67")
        let frame = try Frame.decode(raw)
        XCTAssertEqual(frame.type, .response)
        XCTAssertEqual(frame.flags, .none)
        XCTAssertEqual(frame.id, 1)
        XCTAssertEqual(try CBOR.decode(frame.payload), .string("pong"))

        let encoded = try Frame(type: .response, id: 1, payload: CBOR.encode(.string("pong"))).encode()
        XCTAssertEqual(hexFromData(encoded), hexFromData(raw))
    }

    func testOfficialVector03_RequestGet() throws {
        let raw = dataFromHex("11 00 0002 00000016 82636765747073657373696f6e732e73312e75736572")
        let frame = try Frame.decode(raw)
        XCTAssertEqual(frame.type, .request)
        XCTAssertEqual(frame.id, 2)
        XCTAssertEqual(try CBOR.decode(frame.payload), .array([.string("get"), .string("sessions.s1.user")]))

        let req = TremulaRequest("get", path: "sessions.s1.user")
        let encoded = try Frame(type: .request, id: 2, payload: req.encodePayload()).encode()
        XCTAssertEqual(hexFromData(encoded), hexFromData(raw))
    }

    func testOfficialVector04_RequestSetWithTTL() throws {
        let raw = dataFromHex("11 00 0003 0000001f 84637365746d73657373696f6e732e73312e6e05a16674746c5f6d7319ea60")
        let frame = try Frame.decode(raw)
        XCTAssertEqual(frame.type, .request)
        XCTAssertEqual(frame.id, 3)
        XCTAssertEqual(
            try CBOR.decode(frame.payload),
            .array([.string("set"), .string("sessions.s1.n"), .int(5), .map(["ttl_ms": .int(60_000)])])
        )

        let req = TremulaRequest("set", path: "sessions.s1.n", value: .int(5), opts: ["ttl_ms": .int(60_000)])
        let encoded = try Frame(type: .request, id: 3, payload: req.encodePayload()).encode()
        XCTAssertEqual(hexFromData(encoded), hexFromData(raw))
    }

    func testOfficialVector05_ResponseTrue() throws {
        let raw = dataFromHex("12 00 0003 00000001 f5")
        let frame = try Frame.decode(raw)
        XCTAssertEqual(frame.type, .response)
        XCTAssertEqual(frame.id, 3)
        XCTAssertEqual(try CBOR.decode(frame.payload), .bool(true))

        let encoded = try Frame(type: .response, id: 3, payload: CBOR.encode(.bool(true))).encode()
        XCTAssertEqual(hexFromData(encoded), hexFromData(raw))
    }

    func testOfficialVector06_RequestExpireWithNullValue() throws {
        let raw = dataFromHex("11 00 0004 00000016 84666578706972656161f6a16674746c5f6d731903e8")
        let frame = try Frame.decode(raw)
        XCTAssertEqual(frame.type, .request)
        XCTAssertEqual(frame.id, 4)
        XCTAssertEqual(
            try CBOR.decode(frame.payload),
            .array([.string("expire"), .string("a"), .null, .map(["ttl_ms": .int(1000)])])
        )

        let req = TremulaRequest("expire", path: "a", value: nil, opts: ["ttl_ms": .int(1000)])
        let encoded = try Frame(type: .request, id: 4, payload: req.encodePayload()).encode()
        XCTAssertEqual(hexFromData(encoded), hexFromData(raw))
    }

    func testOfficialVector07_RequestNoReply() throws {
        let raw = dataFromHex("11 01 0000 0000000b 8264696e63726468697473")
        let frame = try Frame.decode(raw)
        XCTAssertEqual(frame.type, .request)
        XCTAssertEqual(frame.flags, .noReply)
        XCTAssertEqual(frame.id, 0)
        XCTAssertEqual(try CBOR.decode(frame.payload), .array([.string("incr"), .string("hits")]))

        let req = TremulaRequest("incr", path: "hits")
        let encoded = try Frame(type: .request, flags: .noReply, id: 0, payload: req.encodePayload()).encode()
        XCTAssertEqual(hexFromData(encoded), hexFromData(raw))
    }

    func testOfficialVector08_ErrorWrongType() throws {
        let raw = dataFromHex("13 00 0005 00000023 a264636f64656957524f4e4754595045676d6573736167656a6e6f742061206c697374")
        let frame = try Frame.decode(raw)
        XCTAssertEqual(frame.type, .error)
        XCTAssertEqual(frame.id, 5)
        let err = try CBOR.decodeError(frame.payload)
        XCTAssertEqual(err, .wrongType("not a list"))

        let encoded = try Frame(type: .error, id: 5, payload: CBOR.encodeError(code: "WRONGTYPE", message: "not a list")).encode()
        XCTAssertEqual(hexFromData(encoded), hexFromData(raw))
    }

    func testOfficialVector09_RequestWatch() throws {
        let raw = dataFromHex("11 00 0006 00000009 826577617463686161")
        let frame = try Frame.decode(raw)
        XCTAssertEqual(frame.type, .request)
        XCTAssertEqual(frame.id, 6)
        XCTAssertEqual(try CBOR.decode(frame.payload), .array([.string("watch"), .string("a")]))

        let req = TremulaRequest("watch", path: "a")
        let encoded = try Frame(type: .request, id: 6, payload: req.encodePayload()).encode()
        XCTAssertEqual(hexFromData(encoded), hexFromData(raw))
    }

    func testOfficialVector10_ResponseWatchAck() throws {
        let raw = dataFromHex("12 00 0006 00000008 a164706174686161")
        let frame = try Frame.decode(raw)
        XCTAssertEqual(frame.type, .response)
        XCTAssertEqual(frame.id, 6)
        XCTAssertEqual(try CBOR.decode(frame.payload), .map(["path": .string("a")]))

        let encoded = try Frame(type: .response, id: 6, payload: CBOR.encode(.map(["path": .string("a")]))).encode()
        XCTAssertEqual(hexFromData(encoded), hexFromData(raw))
    }

    func testOfficialVector11_PushWatchChange() throws {
        let raw = dataFromHex("14 00 0006 00000030 a5646b696e64657761746368656576656e74666368616e6765626f7063736574647061746863612e626576616c756501")
        let frame = try Frame.decode(raw)
        XCTAssertEqual(frame.type, .push)
        XCTAssertEqual(frame.flags, .none)
        XCTAssertEqual(frame.id, 6)
        XCTAssertEqual(
            try CBOR.decode(frame.payload),
            .map([
                "kind": .string("watch"),
                "event": .string("change"),
                "op": .string("set"),
                "path": .string("a.b"),
                "value": .int(1),
            ])
        )

        let payload = CBOR.encodeOrderedMap([
            ("kind", .string("watch")),
            ("event", .string("change")),
            ("op", .string("set")),
            ("path", .string("a.b")),
            ("value", .int(1)),
        ])
        let encoded = try Frame(type: .push, flags: .none, id: 6, payload: payload).encode()
        XCTAssertEqual(hexFromData(encoded), hexFromData(raw))
    }

    func testOfficialVector12_PushWatchEndOfStream() throws {
        let raw = dataFromHex("14 08 0006 0000002e a4646b696e64657761746368656576656e7466636c6f7365646470617468616166726561736f6e666c6167676564")
        let frame = try Frame.decode(raw)
        XCTAssertEqual(frame.type, .push)
        XCTAssertEqual(frame.flags, .endOfStream)
        XCTAssertEqual(frame.id, 6)
        XCTAssertEqual(
            try CBOR.decode(frame.payload),
            .map([
                "kind": .string("watch"),
                "event": .string("closed"),
                "path": .string("a"),
                "reason": .string("lagged"),
            ])
        )

        let payload = CBOR.encodeOrderedMap([
            ("kind", .string("watch")),
            ("event", .string("closed")),
            ("path", .string("a")),
            ("reason", .string("lagged")),
        ])
        let encoded = try Frame(type: .push, flags: .endOfStream, id: 6, payload: payload).encode()
        XCTAssertEqual(hexFromData(encoded), hexFromData(raw))
    }

    func testOfficialVector13_ResponseSetTag258() throws {
        let raw = dataFromHex("12 00 0007 0000000f d90102826161fb3ff8000000000000")
        let frame = try Frame.decode(raw)
        XCTAssertEqual(frame.type, .response)
        XCTAssertEqual(frame.id, 7)
        let decoded = try CBOR.decode(frame.payload)
        XCTAssertEqual(decoded, .set([.string("a"), .double(1.5)]))

        let encoded = try Frame(type: .response, id: 7, payload: CBOR.encode(.set([.string("a"), .double(1.5)]))).encode()
        XCTAssertEqual(hexFromData(encoded), hexFromData(raw))
    }

    func testOfficialVector14_ResponseTimeTag0() throws {
        let raw = dataFromHex("12 00 0008 00000021 c0781e323032362d30312d30325430333a30343a30352e3030303030303030305a")
        let frame = try Frame.decode(raw)
        XCTAssertEqual(frame.type, .response)
        XCTAssertEqual(frame.id, 8)
        let decoded = try CBOR.decode(frame.payload)
        let expectedDate = CBOR.parseRFC3339("2026-01-02T03:04:05Z")!
        XCTAssertEqual(decoded, .time(expectedDate))

        let encoded = try Frame(type: .response, id: 8, payload: CBOR.encode(.time(expectedDate))).encode()
        XCTAssertEqual(hexFromData(encoded), hexFromData(raw))
    }

    // MARK: - CBOR Edge Cases & Strict Validation

    func testCBORPrimitivesAndEdgeCases() throws {
        let values: [TremulaValue] = [
            .null,
            .bool(false),
            .bool(true),
            .int(0),
            .int(23),
            .int(24),
            .int(255),
            .int(256),
            .int(65_535),
            .int(65_536),
            .int(Int64.max),
            .int(-1),
            .int(-24),
            .int(-25),
            .int(-1000),
            .int(Int64.min),
            .double(0.0),
            .double(-3.141592653589793),
            .bytes(Data([0x50, 0x48, 0x00, 0x00, 0x00, 0x01])),
            .string("hello 🌍"),
            .array([1, "two", true, nil]),
            .map(["a": 1, "b": .array([2, 3])]),
            .set([.string("x"), .int(42)]),
            .time(Date(timeIntervalSince1970: 1_767_323_045.125)),
        ]
        for val in values {
            let encoded = CBOR.encode(val)
            let decoded = try CBOR.decode(encoded)
            XCTAssertEqual(decoded, val, "Round-trip failed for \(val)")
        }

        // Undefined (0xf7) decodes as null
        XCTAssertEqual(try CBOR.decode(Data([0xf7])), .null)

        // Float16 (1.5 = 0x3e00, -2.0 = 0xc000, subnormal 0x0001 = 2^-24)
        XCTAssertEqual(try CBOR.decode(Data([0xf9, 0x3e, 0x00])), .double(1.5))
        XCTAssertEqual(try CBOR.decode(Data([0xf9, 0xc0, 0x00])), .double(-2.0))
        XCTAssertEqual(try CBOR.decode(Data([0xf9, 0x00, 0x01])), .double(pow(2.0, -24.0)))
        XCTAssertEqual(try CBOR.decode(Data([0xf9, 0x7c, 0x00])), .double(.infinity))

        // Float32 (1.5 = 0x3fc00000)
        XCTAssertEqual(try CBOR.decode(Data([0xfa, 0x3f, 0xc0, 0x00, 0x00])), .double(1.5))

        // Tag 1 epoch seconds (int & float)
        let epochInt = Data([0xc1, 0x1a, 0x51, 0x4b, 0x67, 0xb0]) // 1363896240
        XCTAssertEqual(try CBOR.decode(epochInt), .time(Date(timeIntervalSince1970: 1_363_896_240)))

        let epochFloat = Data([0xc1]) + CBOR.encode(.double(1_363_896_240.5))
        XCTAssertEqual(try CBOR.decode(epochFloat), .time(Date(timeIntervalSince1970: 1_363_896_240.5)))

        // RFC 3339 timezone offset parsing
        let withOffset = CBOR.parseRFC3339("2026-01-02T05:04:05+02:00")
        XCTAssertEqual(withOffset, CBOR.parseRFC3339("2026-01-02T03:04:05Z"))
    }

    func testCBORStrictRejections() {
        // Indefinite array (0x9f ... 0xff)
        XCTAssertThrowsError(try CBOR.decode(Data([0x9f, 0xff])))
        // Indefinite map
        XCTAssertThrowsError(try CBOR.decode(Data([0xbf, 0xff])))
        // Unsupported tag (tag 2)
        XCTAssertThrowsError(try CBOR.decode(Data([0xc2, 0x40])))
        // Trailing garbage byte
        XCTAssertThrowsError(try CBOR.decode(Data([0xf5, 0x00])))
        // Invalid UTF-8 in text string
        XCTAssertThrowsError(try CBOR.decode(Data([0x62, 0xff, 0xfe])))
        // Duplicate map keys {"a": 1, "a": 2}
        XCTAssertThrowsError(try CBOR.decode(Data([0xa2, 0x61, 0x61, 0x01, 0x61, 0x61, 0x02])))
        // Integer overflow (> Int64.max = 0x1b 0x8000000000000000)
        XCTAssertThrowsError(try CBOR.decode(Data([0x1b, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])))
        // Frame validation: non-NO_REPLY request with id 0
        XCTAssertThrowsError(try Frame(type: .request, flags: .none, id: 0, payload: Data([0x81, 0x64, 0x70, 0x69, 0x6e, 0x67])).encode())
        // Frame validation: NO_REPLY request with id != 0
        XCTAssertThrowsError(try Frame(type: .request, flags: .noReply, id: 1, payload: Data([0x81, 0x64, 0x70, 0x69, 0x6e, 0x67])).encode())
        // Frame validation: END_OF_STREAM on response
        XCTAssertThrowsError(try Frame(type: .response, flags: .endOfStream, id: 1, payload: Data([0xf5])).encode())
    }

    // MARK: - All 4 Official FNV-1a Slot Routing Test Vectors

    func testOfficialSlotRoutingVectors() {
        let router = ShardRouter(slotCount: 256, defaultDepth: 1, rules: ["sessions": 2])

        XCTAssertEqual(router.route("counter"), RouteResult(slot: 99, ownerKey: "counter"))
        XCTAssertEqual(router.route("users.42.name"), RouteResult(slot: 51, ownerKey: "users"))
        XCTAssertEqual(router.route("sessions.s1.user"), RouteResult(slot: 140, ownerKey: "sessions.s1"))
        XCTAssertEqual(router.route("sessions.s2"), RouteResult(slot: 165, ownerKey: "sessions.s2"))

        // Scatter paths & complex expressions
        XCTAssertEqual(router.route("."), .scatter)
        XCTAssertEqual(router.route(""), .scatter)
        XCTAssertEqual(router.route("sessions"), .scatter)
        XCTAssertEqual(router.route("..name"), .scatter)
        XCTAssertEqual(router.route("sessions.s1.cart[0].qty"), RouteResult(slot: 140, ownerKey: "sessions.s1"))
        XCTAssertEqual(router.route("sessions.s1..sku"), RouteResult(slot: 140, ownerKey: "sessions.s1"))
        XCTAssertEqual(router.route("users.42[?(@.active == true)]"), RouteResult(slot: 51, ownerKey: "users"))

        // Longest prefix match wins
        let nestedRouter = ShardRouter(slotCount: 256, defaultDepth: 1, rules: ["a": 2, "a.b": 3])
        XCTAssertEqual(nestedRouter.route("a.b"), .scatter)
        XCTAssertEqual(nestedRouter.route("a.b.c.d").ownerKey, "a.b.c")
        XCTAssertEqual(nestedRouter.route("a.x.y").ownerKey, "a.x")
    }

    // MARK: - WriteId Monotonicity & Oldest Tracking

    func testWriteIdTracking() {
        let ids = WriteIds(session: "sess-1")

        let id1 = ids.take()
        let id2 = ids.take()
        let id3 = ids.take()

        XCTAssertEqual(id1, WriteId(session: "sess-1", number: 1, oldest: 1))
        XCTAssertEqual(id2, WriteId(session: "sess-1", number: 2, oldest: 1))
        XCTAssertEqual(id3, WriteId(session: "sess-1", number: 3, oldest: 1))

        // Out-of-order completion: answering #2 keeps oldest at 1
        ids.answered(id2)
        let id4 = ids.take()
        XCTAssertEqual(id4, WriteId(session: "sess-1", number: 4, oldest: 1))

        // Answering #1 advances oldest past #2 (already answered) directly to #3
        ids.answered(id1)
        let id5 = ids.take()
        XCTAssertEqual(id5, WriteId(session: "sess-1", number: 5, oldest: 3))

        // Answering all remaining resets oldest to next taken number
        ids.answered(id3)
        ids.answered(id4)
        ids.answered(id5)
        let id6 = ids.take()
        XCTAssertEqual(id6, WriteId(session: "sess-1", number: 6, oldest: 6))

        // Attaching write_id to request preserves existing opts
        let req = TremulaRequest("set", path: "a", value: 1, opts: ["consistency": "durable"])
        let attached = id6.attaching(to: req)
        XCTAssertEqual(attached.opts?["consistency"], "durable")
        XCTAssertEqual(attached.opts?["write_id"], .array([.string("sess-1"), .int(6), .int(6)]))
    }
}
