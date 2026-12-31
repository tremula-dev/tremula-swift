import Foundation

/// An idempotency identifier `[session, number, oldest]` attached to cluster writes.
public struct WriteId: Sendable, Equatable, Hashable {
    public let session: String
    public let number: Int64
    public let oldest: Int64

    public init(session: String, number: Int64, oldest: Int64) {
        self.session = session
        self.number = number
        self.oldest = oldest
    }

    public func toValue() -> TremulaValue {
        .array([.string(session), .int(number), .int(oldest)])
    }

    public func attaching(to request: TremulaRequest) -> TremulaRequest {
        var opts = request.opts ?? [:]
        opts["write_id"] = toValue()
        return TremulaRequest(
            request.op,
            path: request.path,
            value: request.value,
            opts: opts,
            planBytes: request.planBytes
        )
    }
}

/// Thread-safe per-slot generator of monotonic `WriteId`s tracking the oldest unanswered write.
public final class WriteIds: @unchecked Sendable {
    public let session: String

    private let lock = NSLock()
    private var nextNumber: Int64 = 0
    /// Strictly ascending list of unanswered write numbers.
    private var unanswered: [Int64] = []

    public init(session: String = WriteIds.randomHex(byteCount: 8)) {
        self.session = session
    }

    /// Allocates the next write number and returns its `WriteId` with the current oldest unanswered number.
    public func take() -> WriteId {
        lock.lock()
        defer { lock.unlock() }
        nextNumber += 1
        let number = nextNumber
        unanswered.append(number)
        let oldest = unanswered.first ?? number
        return WriteId(session: session, number: number, oldest: oldest)
    }

    /// Marks a write id as answered so `oldest` can advance.
    public func answered(_ id: WriteId) {
        lock.lock()
        defer { lock.unlock() }
        if unanswered.first == id.number {
            unanswered.removeFirst()
        } else if let idx = unanswered.firstIndex(of: id.number) {
            unanswered.remove(at: idx)
        }
    }

    public static func randomHex(byteCount: Int) -> String {
        var rng = SystemRandomNumberGenerator()
        let hexChars = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(byteCount * 2)
        for _ in 0..<byteCount {
            let b = UInt8.random(in: 0...255, using: &rng)
            out.append(hexChars[Int(b >> 4)])
            out.append(hexChars[Int(b & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// Command metadata used by `TremulaClusterClient` for routing and idempotent write retries.
public enum TremulaCommands {
    /// Operations that mutate data and must be routed to the slot primary with a `write_id`.
    public static let writeOperations: Set<String> = [
        "set", "merge", "del", "incr", "decr", "incr_float", "toggle",
        "expire", "persist", "touch", "batch", "flush",
        "lease.acquire", "lease.renew", "lease.release",
        "list.push", "list.pop",
        "set.add", "set.rem",
        "zset.add", "zset.rem", "zset.incr", "zset.pop_min", "zset.pop_max",
        "stream.add", "stream.trim",
        "stream.group.create", "stream.group.read", "stream.group.ack",
        "bloom.add",
        "hll.add", "hll.merge",
        "ts.add",
        "bit.set", "bit.op",
        "call",
    ]

    public static func isWrite(_ request: TremulaRequest) -> Bool {
        writeOperations.contains(request.op)
    }

    static func isAboutPlugins(_ request: TremulaRequest) -> Bool {
        request.op.hasPrefix("plugin.")
    }

    static func changesPlugins(_ request: TremulaRequest) -> Bool {
        ["plugin.attach", "plugin.detach", "plugin.prune"].contains(request.op)
    }

    /// Whether this goes back to the former version of a plugin. Doing that twice leads to the version that somebody
    /// wanted to get rid of.
    static func isRollBack(_ request: TremulaRequest) -> Bool {
        guard request.op == "plugin.attach", let former = request.opts?["former"] else { return false }
        return !former.isNull && former.boolValue != false
    }

    /// Extracts all text paths touched by a request (including `sources` and `batch` guards/ops).
    public static func extractPaths(_ request: TremulaRequest) -> [String] {
        var paths = [String]()
        if let p = request.path {
            paths.append(p)
        }
        if let sources = request.opts?["sources"]?.arrayValue {
            for item in sources {
                if let p = item.stringValue {
                    paths.append(p)
                }
            }
        }
        if request.op == "batch" {
            if let guards = request.opts?["guards"]?.arrayValue {
                for g in guards {
                    if let p = g["path"]?.stringValue {
                        paths.append(p)
                    }
                }
            }
            if let ops = request.value?.arrayValue {
                for raw in ops {
                    if let nested = try? TremulaRequest.fromValue(raw) {
                        if let p = nested.path {
                            paths.append(p)
                        }
                        if let sources = nested.opts?["sources"]?.arrayValue {
                            for item in sources {
                                if let p = item.stringValue {
                                    paths.append(p)
                                }
                            }
                        }
                    }
                }
            }
        }
        return paths
    }
}
