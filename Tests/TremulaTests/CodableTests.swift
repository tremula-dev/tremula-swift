import Foundation
import XCTest
@testable import Tremula

final class CodableTests: XCTestCase {
    // MARK: - Test Models

    private struct CartItem: Codable, Equatable, Sendable {
        let sku: String
        let quantity: Int
        let unitPrice: Double

        enum CodingKeys: String, CodingKey {
            case sku
            case quantity = "qty"
            case unitPrice = "unit_price"
        }
    }

    private enum Role: String, Codable, Equatable, Sendable {
        case admin
        case member
        case guest
    }

    private enum Activity: Codable, Equatable, Sendable {
        case login(ip: String)
        case purchase(amount: Double, count: Int)
        case logout
    }

    private struct UserProfile: Codable, Equatable, Sendable {
        let id: UUID
        let userName: String
        let role: Role
        let active: Bool
        let createdAt: Date
        let avatarBytes: Data
        let homepage: URL
        let tags: Set<String>
        let cart: [CartItem]
        let attributes: [String: Int]
        let nickname: String?
        let lastActivity: Activity
        let extra: TremulaValue

        enum CodingKeys: String, CodingKey {
            case id
            case userName = "user_name"
            case role
            case active
            case createdAt = "created_at"
            case avatarBytes = "avatar_bytes"
            case homepage
            case tags
            case cart
            case attributes
            case nickname
            case lastActivity = "last_activity"
            case extra
        }
    }

    private struct AllNumbers: Codable, Equatable {
        let i: Int
        let i8: Int8
        let i16: Int16
        let i32: Int32
        let i64: Int64
        let u: UInt
        let u8: UInt8
        let u16: UInt16
        let u32: UInt32
        let u64: UInt64
        let f: Float
        let d: Double
    }

    private struct OptionalFields: Codable, Equatable {
        let required: String
        let optString: String?
        let optInt: Int?
        let optDate: Date?
        let optData: Data?
    }

    // MARK: - Full Nested Struct, CodingKeys & Native CBOR Types

    func testNestedStructCodingKeysAndNativeWireTypes() throws {
        let encoder = TremulaEncoder()
        let decoder = TremulaDecoder()

        let created = try XCTUnwrap(CBOR.parseRFC3339("2026-04-10T12:34:56.789000000Z"))
        let avatar = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a])
        let profile = UserProfile(
            id: UUID(),
            userName: "alice",
            role: .admin,
            active: true,
            createdAt: created,
            avatarBytes: avatar,
            homepage: URL(string: "https://example.com/alice")!,
            tags: ["swift", "cbor", "tremula"],
            cart: [
                CartItem(sku: "A1", quantity: 2, unitPrice: 19.99),
                CartItem(sku: "B2", quantity: 1, unitPrice: 5.5),
            ],
            attributes: ["level": 7, "streak": 42],
            nickname: nil,
            lastActivity: .purchase(amount: 45.48, count: 3),
            extra: .map(["raw_bytes": .bytes(Data([1, 2, 3])), "flag": .bool(false)])
        )

        let encoded = try encoder.encode(profile)
        guard case .map(let map) = encoded else {
            return XCTFail("Expected .map, got \(encoded)")
        }

        // Verify CodingKeys renaming
        XCTAssertEqual(map["user_name"], .string("alice"))
        XCTAssertNil(map["userName"])
        XCTAssertEqual(map["role"], .string("admin"))
        XCTAssertEqual(map["active"], .bool(true))
        XCTAssertEqual(map["homepage"], .string("https://example.com/alice"))
        XCTAssertEqual(map["id"], .string(profile.id.uuidString))
        XCTAssertNil(map["nickname"])

        // Verify Date encoded natively as .time (CBOR Tag 0 RFC 3339), NOT a double
        XCTAssertEqual(map["created_at"], .time(created))

        // Verify Data encoded natively as .bytes (CBOR major type 2)
        XCTAssertEqual(map["avatar_bytes"], .bytes(avatar))

        // Verify Set<String> encoded natively as .set (CBOR Tag 258)
        if case .set(let tagItems) = map["tags"] {
            XCTAssertEqual(Set(tagItems), Set([.string("swift"), .string("cbor"), .string("tremula")]))
        } else {
            XCTFail("Expected .set for tags, got \(String(describing: map["tags"]))")
        }

        // Verify nested CartItem CodingKeys
        if case .array(let cartArr) = map["cart"] {
            XCTAssertEqual(cartArr.count, 2)
            XCTAssertEqual(cartArr[0]["qty"], .int(2))
            XCTAssertEqual(cartArr[0]["unit_price"], .double(19.99))
        } else {
            XCTFail("Expected .array for cart")
        }

        // Round-trip through actual CBOR bytes and back via TremulaDecoder
        let cborBytes = CBOR.encode(encoded)
        let wireValue = try CBOR.decode(cborBytes)
        let decoded = try decoder.decode(UserProfile.self, from: wireValue)
        XCTAssertEqual(decoded, profile)
    }

    // MARK: - Date Native, Numeric Epoch, and RFC 3339 String Decoding

    func testDateEncodingAndFlexibleDecoding() throws {
        let encoder = TremulaEncoder()
        let decoder = TremulaDecoder()

        let ts = Date(timeIntervalSince1970: 1_700_000_000.25)
        let encoded = try encoder.encode(ts)
        guard case .time(let encodedDate) = encoded else {
            return XCTFail("Expected Date to encode as .time, got \(encoded)")
        }
        XCTAssertEqual(encodedDate.timeIntervalSince1970, ts.timeIntervalSince1970, accuracy: 0.000001)

        // Decode from .time
        let fromTime = try decoder.decode(Date.self, from: .time(ts))
        XCTAssertEqual(fromTime.timeIntervalSince1970, ts.timeIntervalSince1970, accuracy: 0.000001)

        // Decode from .double epoch
        let fromDouble = try decoder.decode(Date.self, from: .double(1_700_000_000.5))
        XCTAssertEqual(fromDouble.timeIntervalSince1970, 1_700_000_000.5, accuracy: 0.000001)

        // Decode from .int epoch
        let fromInt = try decoder.decode(Date.self, from: .int(1_700_000_000))
        XCTAssertEqual(fromInt.timeIntervalSince1970, 1_700_000_000.0, accuracy: 0.000001)

        // Decode from RFC 3339 string
        let fromString = try decoder.decode(Date.self, from: .string("2026-01-02T03:04:05Z"))
        XCTAssertEqual(CBOR.formatRFC3339UTC(fromString), "2026-01-02T03:04:05.000000000Z")
    }

    // MARK: - Data Native .bytes

    func testDataEncodingAndDecoding() throws {
        let encoder = TremulaEncoder()
        let decoder = TremulaDecoder()

        let raw = Data([0x00, 0x01, 0xfe, 0xff])
        let encoded = try encoder.encode(raw)
        XCTAssertEqual(encoded, .bytes(raw))

        let decoded = try decoder.decode(Data.self, from: encoded)
        XCTAssertEqual(decoded, raw)
    }

    // MARK: - Set Decoding from Both .set (Tag 258) and .array

    func testSetDecodesFromBothTag258SetAndArray() throws {
        let decoder = TremulaDecoder()

        let fromSet = try decoder.decode(
            Set<String>.self,
            from: .set([.string("a"), .string("b"), .string("c")])
        )
        XCTAssertEqual(fromSet, ["a", "b", "c"])

        let fromArray = try decoder.decode(
            Set<String>.self,
            from: .array([.string("x"), .string("y"), .string("x")])
        )
        XCTAssertEqual(fromArray, ["x", "y"])

        // Also test inside a struct
        struct Bag: Codable, Equatable {
            let items: Set<Int>
        }
        let bagFromSet = try decoder.decode(Bag.self, from: .map(["items": .set([.int(1), .int(2)])]))
        let bagFromArray = try decoder.decode(Bag.self, from: .map(["items": .array([.int(1), .int(2)])]))
        XCTAssertEqual(bagFromSet, Bag(items: [1, 2]))
        XCTAssertEqual(bagFromArray, Bag(items: [1, 2]))
    }

    // MARK: - All Integer & Floating-Point Types

    func testAllNumericTypesRoundTrip() throws {
        let encoder = TremulaEncoder()
        let decoder = TremulaDecoder()

        let nums = AllNumbers(
            i: -123_456,
            i8: -128,
            i16: 32_767,
            i32: -2_000_000_000,
            i64: Int64.min,
            u: 987_654,
            u8: 255,
            u16: 65_535,
            u32: 4_000_000_000,
            u64: UInt64(Int64.max),
            f: 3.5,
            d: -1234.56789
        )

        let encoded = try encoder.encode(nums)
        let decoded = try decoder.decode(AllNumbers.self, from: encoded)
        XCTAssertEqual(decoded, nums)

        // Double/Float can also decode from .int
        let floatFromInt = try decoder.decode(Float.self, from: .int(42))
        XCTAssertEqual(floatFromInt, 42.0)
        let doubleFromInt = try decoder.decode(Double.self, from: .int(-99))
        XCTAssertEqual(doubleFromInt, -99.0)
    }

    // MARK: - Optionals, Missing Keys, Null Values, Dictionaries & Enums

    func testOptionalsMissingAndNull() throws {
        let decoder = TremulaDecoder()

        // Missing optional keys
        let decodedMissing = try decoder.decode(
            OptionalFields.self,
            from: .map(["required": .string("hello")])
        )
        XCTAssertEqual(
            decodedMissing,
            OptionalFields(required: "hello", optString: nil, optInt: nil, optDate: nil, optData: nil)
        )

        // Explicit .null optional keys
        let decodedNulls = try decoder.decode(
            OptionalFields.self,
            from: .map([
                "required": .string("hello"),
                "optString": .null,
                "optInt": .null,
                "optDate": .null,
                "optData": .null,
            ])
        )
        XCTAssertEqual(decodedNulls, decodedMissing)

        // Top-level optional
        let nilString = try decoder.decode(String?.self, from: .null)
        XCTAssertNil(nilString)
        let someString = try decoder.decode(String?.self, from: .string("ok"))
        XCTAssertEqual(someString, "ok")

        // Array with optionals
        let encodedOptArr = try TremulaEncoder().encode([1, nil, 3] as [Int?])
        XCTAssertEqual(encodedOptArr, .array([.int(1), .null, .int(3)]))
        let decodedOptArr = try decoder.decode([Int?].self, from: encodedOptArr)
        XCTAssertEqual(decodedOptArr, [1, nil, 3])
    }

    func testEnumsAndDictionaries() throws {
        let encoder = TremulaEncoder()
        let decoder = TremulaDecoder()

        let activities: [Activity] = [
            .login(ip: "127.0.0.1"),
            .purchase(amount: 12.5, count: 2),
            .logout,
        ]
        let encoded = try encoder.encode(activities)
        let decoded = try decoder.decode([Activity].self, from: encoded)
        XCTAssertEqual(decoded, activities)

        let dict: [String: [Int]] = ["a": [1, 2], "b": []]
        let encodedDict = try encoder.encode(dict)
        let decodedDict = try decoder.decode([String: [Int]].self, from: encodedDict)
        XCTAssertEqual(decodedDict, dict)
    }

    // MARK: - Error Handling

    func testDecodingAndEncodingErrors() throws {
        let encoder = TremulaEncoder()
        let decoder = TremulaDecoder()

        // Unsigned overflow > Int64.max throws EncodingError.invalidValue
        XCTAssertThrowsError(try encoder.encode(UInt64.max)) { err in
            guard case EncodingError.invalidValue = err else {
                return XCTFail("Expected EncodingError.invalidValue, got \(err)")
            }
        }

        // Missing required key throws DecodingError.keyNotFound
        XCTAssertThrowsError(try decoder.decode(OptionalFields.self, from: .map([:]))) { err in
            guard case DecodingError.keyNotFound(let key, _) = err else {
                return XCTFail("Expected DecodingError.keyNotFound, got \(err)")
            }
            XCTAssertEqual(key.stringValue, "required")
        }

        // Type mismatch throws DecodingError.typeMismatch
        XCTAssertThrowsError(try decoder.decode(Int.self, from: .string("not-an-int"))) { err in
            guard case DecodingError.typeMismatch = err else {
                return XCTFail("Expected DecodingError.typeMismatch, got \(err)")
            }
        }

        // Null for non-optional throws DecodingError.valueNotFound
        XCTAssertThrowsError(try decoder.decode(String.self, from: .null)) { err in
            guard case DecodingError.valueNotFound = err else {
                return XCTFail("Expected DecodingError.valueNotFound, got \(err)")
            }
        }

        // Integer out of range throws DecodingError.dataCorrupted
        XCTAssertThrowsError(try decoder.decode(Int8.self, from: .int(1000))) { err in
            guard case DecodingError.dataCorrupted = err else {
                return XCTFail("Expected DecodingError.dataCorrupted, got \(err)")
            }
        }

        // Negative integer into UInt throws DecodingError.dataCorrupted
        XCTAssertThrowsError(try decoder.decode(UInt.self, from: .int(-1))) { err in
            guard case DecodingError.dataCorrupted = err else {
                return XCTFail("Expected DecodingError.dataCorrupted, got \(err)")
            }
        }

        // Wrong type for Data throws DecodingError.typeMismatch
        XCTAssertThrowsError(try decoder.decode(Data.self, from: .string("abc"))) { err in
            guard case DecodingError.typeMismatch = err else {
                return XCTFail("Expected DecodingError.typeMismatch, got \(err)")
            }
        }

        // Invalid RFC 3339 string for Date throws DecodingError.dataCorrupted
        XCTAssertThrowsError(try decoder.decode(Date.self, from: .string("not-a-date"))) { err in
            guard case DecodingError.dataCorrupted = err else {
                return XCTFail("Expected DecodingError.dataCorrupted, got \(err)")
            }
        }
    }
}
