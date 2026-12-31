import Foundation

/// The slot-routing result for a Tremula path.
public struct RouteResult: Sendable, Equatable {
    public let slot: Int?
    public let ownerKey: String?

    public init(slot: Int?, ownerKey: String?) {
        self.slot = slot
        self.ownerKey = ownerKey
    }

    public var isSingleShard: Bool {
        slot != nil
    }

    public static let scatter = RouteResult(slot: nil, ownerKey: nil)
}

/// Routes path expressions to slots using FNV-1a 64-bit hashing and configurable
/// namespace shard-depth rules.
public struct ShardRouter: Sendable, Equatable {
    public static let defaultSlots = 256
    private static let fnvOffsetBasis: UInt64 = 14_695_981_039_346_656_037 // 0xcbf29ce484222325
    private static let fnvPrime: UInt64 = 1_099_511_628_211 // 0x100000001b3

    public let slotCount: Int
    public let defaultDepth: Int
    public let rules: [String: Int]

    private let sortedRules: [(keys: [String], depth: Int)]

    public init(slotCount: Int = defaultSlots, defaultDepth: Int = 1, rules: [String: Int] = [:]) {
        precondition(slotCount >= 1, "slotCount must be >= 1")
        precondition(defaultDepth >= 1, "defaultDepth must be >= 1")
        self.slotCount = slotCount
        self.defaultDepth = defaultDepth
        self.rules = rules
        self.sortedRules = rules
            .map { (keys: $0.key.split(separator: ".").map(String.init), depth: $0.value) }
            .sorted {
                if $0.keys.count != $1.keys.count {
                    return $0.keys.count > $1.keys.count
                }
                return $0.keys.lexicographicallyPrecedes($1.keys)
            }
    }

    public static func == (lhs: ShardRouter, rhs: ShardRouter) -> Bool {
        lhs.slotCount == rhs.slotCount && lhs.defaultDepth == rhs.defaultDepth && lhs.rules == rhs.rules
    }

    /// Routes a path string to its owning slot, or `.scatter` if the path spans multiple slots.
    public func route(_ path: String) -> RouteResult {
        let keys = ShardRouter.extractLeadingSimpleKeys(path)
        guard !keys.isEmpty else { return .scatter }

        let targetDepth = depth(for: keys)
        guard keys.count >= targetDepth else { return .scatter }

        let prefix = keys[0..<targetDepth]
        let hash = ShardRouter.fnv1a64(prefix)
        let slot = Int(hash % UInt64(slotCount))
        let ownerKey = targetDepth == 1 ? prefix[0] : prefix.joined(separator: ".")
        return RouteResult(slot: slot, ownerKey: ownerKey)
    }

    /// Convenience helper returning just the slot index, or `nil` for scatter paths.
    public func slot(for path: String) -> Int? {
        route(path).slot
    }

    /// Computes unsigned 64-bit FNV-1a over `keys` joined by a single `0x00` byte.
    public static func fnv1a64(_ keys: ArraySlice<String>) -> UInt64 {
        var hash = fnvOffsetBasis
        var first = true
        for key in keys {
            if !first {
                hash ^= 0
                hash &*= fnvPrime
            }
            first = false
            for byte in key.utf8 {
                hash ^= UInt64(byte)
                hash &*= fnvPrime
            }
        }
        return hash
    }

    /// Extracts leading simple key segments (`[A-Za-z0-9_-]+`) separated by `.`,
    /// stopping before wildcards, recursive descent (`..`), subscripts (`[`), filters, etc.
    public static func extractLeadingSimpleKeys(_ path: String) -> [String] {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty else { return [] }
        if bytes.count == 1 && bytes[0] == 0x2e { // "."
            return []
        }

        var keys = [String]()
        var i = 0
        while i < bytes.count {
            let start = i
            while i < bytes.count && isSimpleKeyByte(bytes[i]) {
                i += 1
            }
            if i == start {
                break
            }
            keys.append(String(decoding: bytes[start..<i], as: UTF8.self))
            if i == bytes.count {
                break
            }
            if bytes[i] == 0x2e { // '.'
                i += 1
                // Stop if trailing dot or non-simple-key follows (e.g. "..", ".*", ".[")
                if i >= bytes.count || !isSimpleKeyByte(bytes[i]) {
                    break
                }
            } else {
                // Stop before '[', '*', '?', etc.
                break
            }
        }
        return keys
    }

    private func depth(for leadingKeys: [String]) -> Int {
        for rule in sortedRules {
            let count = rule.keys.count
            if count > leadingKeys.count { continue }
            var matched = true
            for i in 0..<count {
                if leadingKeys[i] != rule.keys[i] {
                    matched = false
                    break
                }
            }
            if matched {
                return rule.depth
            }
        }
        return defaultDepth
    }

    private static func isSimpleKeyByte(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5a) // A-Z
            || (b >= 0x61 && b <= 0x7a) // a-z
            || (b >= 0x30 && b <= 0x39) // 0-9
            || b == 0x5f // _
            || b == 0x2d // -
    }
}
