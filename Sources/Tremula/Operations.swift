import Foundation

/// Common high-level Tremula operation surface shared by `TremulaClient`, `TremulaClusterClient`, and what their
/// `withIdentity` returns.
public protocol TremulaOperations: Sendable {
    func call(_ request: TremulaRequest) async throws -> TremulaValue
    func pipeline(_ requests: [TremulaRequest]) async throws -> [TremulaValue]
}

public extension TremulaOperations {
    func call(
        _ op: String,
        path: String? = nil,
        value: TremulaValue? = nil,
        opts: [String: TremulaValue]? = nil
    ) async throws -> TremulaValue {
        try await call(TremulaRequest(op, path: path, value: value, opts: opts))
    }

    // MARK: - Connection & Admin

    func ping(_ message: String? = nil) async throws -> TremulaValue {
        try await call("ping", value: message.map { .string($0) })
    }

    /// Asks a node about itself.
    func hello() async throws -> [String: TremulaValue] {
        try expectMap(await call("hello"), op: "hello")
    }

    func info() async throws -> [String: TremulaValue] {
        try expectMap(await call("info"), op: "info")
    }

    func metrics() async throws -> [String: TremulaValue] {
        try expectMap(await call("metrics"), op: "metrics")
    }

    func dbsize() async throws -> Int64 {
        try expectInt(await call("dbsize"), op: "dbsize")
    }

    @discardableResult
    func flush(consistency: String? = nil) async throws -> Bool {
        try expectBool(await call("flush", opts: Self.buildOpts(consistency: consistency)), op: "flush")
    }

    @discardableResult
    func save(all: Bool = false) async throws -> Int64 {
        let opts: [String: TremulaValue]? = all ? ["all": .bool(true)] : nil
        return try expectInt(await call("save", opts: opts), op: "save")
    }

    func memoryUsage(_ path: String) async throws -> Int64? {
        let val = try await call("memory.usage", path: path)
        if val.isNull { return nil }
        return try expectInt(val, op: "memory.usage")
    }

    func memoryStats() async throws -> [String: TremulaValue] {
        try expectMap(await call("memory.stats"), op: "memory.stats")
    }

    func memoryTop(limit: Int64 = 10) async throws -> [TremulaValue] {
        try expectArray(await call("memory.top", opts: ["limit": .int(limit)]), op: "memory.top")
    }

    @discardableResult
    func shardSetDepth(_ prefix: String, depth: Int) async throws -> Bool {
        try expectBool(await call("shard.set_depth", path: prefix, value: .int(Int64(depth))), op: "shard.set_depth")
    }

    @discardableResult
    func shardDelDepth(_ prefix: String) async throws -> Bool {
        try expectBool(await call("shard.del_depth", path: prefix), op: "shard.del_depth")
    }

    func shardRules() async throws -> [String: TremulaValue] {
        try expectMap(await call("shard.rules"), op: "shard.rules")
    }

    func shardRoute(_ path: String) async throws -> [String: TremulaValue] {
        try expectMap(await call("shard.route", path: path), op: "shard.route")
    }

    func shardStats() async throws -> [TremulaValue] {
        try expectArray(await call("shard.stats"), op: "shard.stats")
    }

    func clusterTopology() async throws -> [String: TremulaValue] {
        try expectMap(await call("cluster.topology"), op: "cluster.topology")
    }

    func clusterDrain(node: String? = nil) async throws -> [String: TremulaValue] {
        try expectMap(await call("cluster.drain", value: node.map { .string($0) }), op: "cluster.drain")
    }

    func clusterUpgrade() async throws -> [String: TremulaValue] {
        try expectMap(await call("cluster.upgrade"), op: "cluster.upgrade")
    }

    // MARK: - Tree Operations

    func get(_ path: String, consistency: String? = nil) async throws -> TremulaValue {
        try await call("get", path: path, opts: Self.buildOpts(consistency: consistency))
    }

    func get<T: Decodable>(
        _ path: String,
        as type: T.Type,
        consistency: String? = nil
    ) async throws -> T? {
        let raw = try await get(path, consistency: consistency)
        if raw.isNull { return nil }
        return try TremulaDecoder().decode(type, from: raw)
    }

    func getMeta(_ path: String, consistency: String? = nil) async throws -> [String: TremulaValue]? {
        let val = try await call("get_meta", path: path, opts: Self.buildOpts(consistency: consistency))
        if val.isNull { return nil }
        return try expectMap(val, op: "get_meta")
    }

    @discardableResult
    func set(
        _ path: String,
        value: TremulaValue,
        ttlMs: Int64? = nil,
        ttlS: Int64? = nil,
        idleTtlMs: Int64? = nil,
        expiresAt: Date? = nil,
        nx: Bool = false,
        xx: Bool = false,
        keepTtl: Bool = false,
        ifVersion: Int64? = nil,
        consistency: String? = nil
    ) async throws -> Bool {
        let opts = Self.buildOpts(
            ttlMs: ttlMs,
            ttlS: ttlS,
            idleTtlMs: idleTtlMs,
            expiresAt: expiresAt,
            nx: nx,
            xx: xx,
            keepTtl: keepTtl,
            ifVersion: ifVersion,
            consistency: consistency
        )
        return try expectBool(await call("set", path: path, value: value, opts: opts), op: "set")
    }

    @discardableResult
    func set<T: Encodable>(
        _ path: String,
        encodable value: T,
        ttlMs: Int64? = nil,
        ttlS: Int64? = nil,
        idleTtlMs: Int64? = nil,
        expiresAt: Date? = nil,
        nx: Bool = false,
        xx: Bool = false,
        keepTtl: Bool = false,
        ifVersion: Int64? = nil,
        consistency: String? = nil
    ) async throws -> Bool {
        let encoded = try TremulaEncoder().encode(value)
        return try await set(
            path,
            value: encoded,
            ttlMs: ttlMs,
            ttlS: ttlS,
            idleTtlMs: idleTtlMs,
            expiresAt: expiresAt,
            nx: nx,
            xx: xx,
            keepTtl: keepTtl,
            ifVersion: ifVersion,
            consistency: consistency
        )
    }

    @discardableResult
    func merge(
        _ path: String,
        value: TremulaValue,
        ttlMs: Int64? = nil,
        ttlS: Int64? = nil,
        expiresAt: Date? = nil,
        consistency: String? = nil
    ) async throws -> Bool {
        let opts = Self.buildOpts(ttlMs: ttlMs, ttlS: ttlS, expiresAt: expiresAt, consistency: consistency)
        return try expectBool(await call("merge", path: path, value: value, opts: opts), op: "merge")
    }

    @discardableResult
    func merge<T: Encodable>(
        _ path: String,
        encodable value: T,
        ttlMs: Int64? = nil,
        ttlS: Int64? = nil,
        expiresAt: Date? = nil,
        consistency: String? = nil
    ) async throws -> Bool {
        let encoded = try TremulaEncoder().encode(value)
        return try await merge(
            path,
            value: encoded,
            ttlMs: ttlMs,
            ttlS: ttlS,
            expiresAt: expiresAt,
            consistency: consistency
        )
    }

    @discardableResult
    func del(_ path: String, consistency: String? = nil) async throws -> Int64 {
        try expectInt(await call("del", path: path, opts: Self.buildOpts(consistency: consistency)), op: "del")
    }

    func exists(_ path: String, consistency: String? = nil) async throws -> Bool {
        try expectBool(await call("exists", path: path, opts: Self.buildOpts(consistency: consistency)), op: "exists")
    }

    func type(_ path: String, consistency: String? = nil) async throws -> String {
        try expectString(await call("type", path: path, opts: Self.buildOpts(consistency: consistency)), op: "type")
    }

    func children(_ path: String = ".", consistency: String? = nil) async throws -> [String] {
        let arr = try expectArray(await call("children", path: path, opts: Self.buildOpts(consistency: consistency)), op: "children")
        return try arr.map { try expectString($0, op: "children") }
    }

    @discardableResult
    func incr(_ path: String, delta: Int64 = 1, consistency: String? = nil) async throws -> Int64 {
        let val: TremulaValue? = (delta == 1) ? nil : .int(delta)
        return try expectInt(await call("incr", path: path, value: val, opts: Self.buildOpts(consistency: consistency)), op: "incr")
    }

    @discardableResult
    func decr(_ path: String, delta: Int64 = 1, consistency: String? = nil) async throws -> Int64 {
        let val: TremulaValue? = (delta == 1) ? nil : .int(delta)
        return try expectInt(await call("decr", path: path, value: val, opts: Self.buildOpts(consistency: consistency)), op: "decr")
    }

    @discardableResult
    func incrFloat(_ path: String, delta: Double, consistency: String? = nil) async throws -> Double {
        try expectDouble(await call("incr_float", path: path, value: .double(delta), opts: Self.buildOpts(consistency: consistency)), op: "incr_float")
    }

    @discardableResult
    func toggle(_ path: String, consistency: String? = nil) async throws -> Bool {
        try expectBool(await call("toggle", path: path, opts: Self.buildOpts(consistency: consistency)), op: "toggle")
    }

    @discardableResult
    func expire(
        _ path: String,
        ttlMs: Int64? = nil,
        ttlS: Int64? = nil,
        idleTtlMs: Int64? = nil,
        expiresAt: Date? = nil,
        consistency: String? = nil
    ) async throws -> Bool {
        let opts = Self.buildOpts(ttlMs: ttlMs, ttlS: ttlS, idleTtlMs: idleTtlMs, expiresAt: expiresAt, consistency: consistency)
        return try expectBool(await call("expire", path: path, opts: opts), op: "expire")
    }

    @discardableResult
    func persist(_ path: String, consistency: String? = nil) async throws -> Bool {
        try expectBool(await call("persist", path: path, opts: Self.buildOpts(consistency: consistency)), op: "persist")
    }

    @discardableResult
    func touch(_ path: String, consistency: String? = nil) async throws -> Bool {
        try expectBool(await call("touch", path: path, opts: Self.buildOpts(consistency: consistency)), op: "touch")
    }

    func pttl(_ path: String, consistency: String? = nil) async throws -> Int64 {
        try expectInt(await call("pttl", path: path, opts: Self.buildOpts(consistency: consistency)), op: "pttl")
    }

    func ttl(_ path: String, consistency: String? = nil) async throws -> Int64 {
        let ms = try await pttl(path, consistency: consistency)
        return ms < 0 ? ms : (ms + 500) / 1000
    }

    func batch(
        _ ops: [TremulaRequest],
        guards: [[String: TremulaValue]] = [],
        path: String? = nil,
        consistency: String? = nil
    ) async throws -> [String: TremulaValue] {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        if !guards.isEmpty {
            opts["guards"] = .array(guards.map { .map($0) })
        }
        let val = TremulaValue.array(ops.map { $0.toValue() })
        return try expectMap(await call("batch", path: path, value: val, opts: opts.isEmpty ? nil : opts), op: "batch")
    }

    // MARK: - Leases

    func leaseAcquire(
        _ path: String,
        ttlMs: Int64,
        owner: String,
        consistency: String? = nil
    ) async throws -> [String: TremulaValue] {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["ttl_ms"] = .int(ttlMs)
        return try expectMap(await call("lease.acquire", path: path, value: .string(owner), opts: opts), op: "lease.acquire")
    }

    func leaseRenew(
        _ path: String,
        fence: Int64,
        ttlMs: Int64,
        consistency: String? = nil
    ) async throws -> [String: TremulaValue] {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["ttl_ms"] = .int(ttlMs)
        return try expectMap(await call("lease.renew", path: path, value: .int(fence), opts: opts), op: "lease.renew")
    }

    @discardableResult
    func leaseRelease(
        _ path: String,
        fence: Int64,
        consistency: String? = nil
    ) async throws -> Bool {
        try expectBool(await call("lease.release", path: path, value: .int(fence), opts: Self.buildOpts(consistency: consistency)), op: "lease.release")
    }

    // MARK: - Lists

    @discardableResult
    func listPush(
        _ path: String,
        values: [TremulaValue],
        left: Bool = false,
        consistency: String? = nil
    ) async throws -> Int64 {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        if left { opts["left"] = .bool(true) }
        return try expectInt(await call("list.push", path: path, value: .array(values), opts: opts.isEmpty ? nil : opts), op: "list.push")
    }

    func listPop(
        _ path: String,
        left: Bool = false,
        consistency: String? = nil
    ) async throws -> TremulaValue {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        if left { opts["left"] = .bool(true) }
        return try await call("list.pop", path: path, opts: opts.isEmpty ? nil : opts)
    }

    func listRange(
        _ path: String,
        start: Int64 = 0,
        stop: Int64 = -1,
        consistency: String? = nil
    ) async throws -> [TremulaValue] {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["start"] = .int(start)
        opts["stop"] = .int(stop)
        return try expectArray(await call("list.range", path: path, opts: opts), op: "list.range")
    }

    func listLen(_ path: String, consistency: String? = nil) async throws -> Int64 {
        try expectInt(await call("list.len", path: path, opts: Self.buildOpts(consistency: consistency)), op: "list.len")
    }

    // MARK: - Sets

    @discardableResult
    func setAdd(_ path: String, members: [TremulaValue], consistency: String? = nil) async throws -> Int64 {
        try expectInt(await call("set.add", path: path, value: .array(members), opts: Self.buildOpts(consistency: consistency)), op: "set.add")
    }

    @discardableResult
    func setRem(_ path: String, members: [TremulaValue], consistency: String? = nil) async throws -> Int64 {
        try expectInt(await call("set.rem", path: path, value: .array(members), opts: Self.buildOpts(consistency: consistency)), op: "set.rem")
    }

    func setMembers(_ path: String, consistency: String? = nil) async throws -> [TremulaValue] {
        let val = try await call("set.members", path: path, opts: Self.buildOpts(consistency: consistency))
        if let items = val.setValue {
            return items
        }
        throw TremulaError.protocolError("Unexpected response for set.members: \(val)")
    }

    func setIsMember(_ path: String, member: TremulaValue, consistency: String? = nil) async throws -> Bool {
        try expectBool(await call("set.is_member", path: path, value: member, opts: Self.buildOpts(consistency: consistency)), op: "set.is_member")
    }

    func setCard(_ path: String, consistency: String? = nil) async throws -> Int64 {
        try expectInt(await call("set.card", path: path, opts: Self.buildOpts(consistency: consistency)), op: "set.card")
    }

    // MARK: - Sorted Sets

    @discardableResult
    func zsetAdd(
        _ path: String,
        member: TremulaValue,
        score: Double,
        consistency: String? = nil
    ) async throws -> Int64 {
        try await zsetAdd(path, entries: [(member, score)], consistency: consistency)
    }

    @discardableResult
    func zsetAdd(
        _ path: String,
        entries: [(TremulaValue, Double)],
        consistency: String? = nil
    ) async throws -> Int64 {
        let pairs: [TremulaValue] = entries.map { .array([$0.0, .double($0.1)]) }
        return try expectInt(await call("zset.add", path: path, value: .array(pairs), opts: Self.buildOpts(consistency: consistency)), op: "zset.add")
    }

    @discardableResult
    func zsetRem(_ path: String, members: [TremulaValue], consistency: String? = nil) async throws -> Int64 {
        try expectInt(await call("zset.rem", path: path, value: .array(members), opts: Self.buildOpts(consistency: consistency)), op: "zset.rem")
    }

    func zsetScore(_ path: String, member: TremulaValue, consistency: String? = nil) async throws -> Double? {
        let val = try await call("zset.score", path: path, value: member, opts: Self.buildOpts(consistency: consistency))
        if val.isNull { return nil }
        return try expectDouble(val, op: "zset.score")
    }

    func zsetRank(
        _ path: String,
        member: TremulaValue,
        reverse: Bool = false,
        consistency: String? = nil
    ) async throws -> Int64? {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["reverse"] = .bool(reverse)
        let val = try await call("zset.rank", path: path, value: member, opts: opts)
        if val.isNull { return nil }
        return try expectInt(val, op: "zset.rank")
    }

    func zsetRange(
        _ path: String,
        start: Int64 = 0,
        stop: Int64 = -1,
        reverse: Bool = false,
        consistency: String? = nil
    ) async throws -> [TremulaValue] {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["start"] = .int(start)
        opts["stop"] = .int(stop)
        opts["reverse"] = .bool(reverse)
        return try expectArray(await call("zset.range", path: path, opts: opts), op: "zset.range")
    }

    func zsetRangeByScore(
        _ path: String,
        min: Double? = nil,
        max: Double? = nil,
        limit: Int64? = nil,
        reverse: Bool = false,
        consistency: String? = nil
    ) async throws -> [TremulaValue] {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        if let min { opts["min"] = .double(min) }
        if let max { opts["max"] = .double(max) }
        if let limit { opts["limit"] = .int(limit) }
        if reverse { opts["reverse"] = .bool(true) }
        return try expectArray(await call("zset.range_by_score", path: path, opts: opts.isEmpty ? nil : opts), op: "zset.range_by_score")
    }

    @discardableResult
    func zsetIncr(
        _ path: String,
        member: TremulaValue,
        delta: Double,
        consistency: String? = nil
    ) async throws -> Double {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["delta"] = .double(delta)
        return try expectDouble(await call("zset.incr", path: path, value: member, opts: opts), op: "zset.incr")
    }

    func zsetCard(_ path: String, consistency: String? = nil) async throws -> Int64 {
        try expectInt(await call("zset.card", path: path, opts: Self.buildOpts(consistency: consistency)), op: "zset.card")
    }

    func zsetPopMin(
        _ path: String,
        count: Int64? = nil,
        consistency: String? = nil
    ) async throws -> [TremulaValue] {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        if let count { opts["count"] = .int(count) }
        return try expectArray(await call("zset.pop_min", path: path, opts: opts.isEmpty ? nil : opts), op: "zset.pop_min")
    }

    func zsetPopMax(
        _ path: String,
        count: Int64? = nil,
        consistency: String? = nil
    ) async throws -> [TremulaValue] {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        if let count { opts["count"] = .int(count) }
        return try expectArray(await call("zset.pop_max", path: path, opts: opts.isEmpty ? nil : opts), op: "zset.pop_max")
    }

    // MARK: - Streams

    @discardableResult
    func streamAdd(
        _ path: String,
        payload: TremulaValue? = nil,
        maxLen: Int64? = nil,
        maxAgeMs: Int64? = nil,
        id: String? = nil,
        consistency: String? = nil
    ) async throws -> String {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        if let maxLen { opts["max_len"] = .int(maxLen) }
        if let maxAgeMs { opts["max_age_ms"] = .int(maxAgeMs) }
        if let id { opts["id"] = .string(id) }
        return try expectString(await call("stream.add", path: path, value: payload, opts: opts.isEmpty ? nil : opts), op: "stream.add")
    }

    func streamRange(
        _ path: String,
        start: String = "-",
        stop: String = "+",
        count: Int64? = nil,
        consistency: String? = nil
    ) async throws -> [TremulaValue] {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["start"] = .string(start)
        opts["end"] = .string(stop)
        if let count { opts["count"] = .int(count) }
        return try expectArray(await call("stream.range", path: path, opts: opts), op: "stream.range")
    }

    func streamLen(_ path: String, consistency: String? = nil) async throws -> Int64 {
        try expectInt(await call("stream.len", path: path, opts: Self.buildOpts(consistency: consistency)), op: "stream.len")
    }

    @discardableResult
    func streamTrim(
        _ path: String,
        maxLen: Int64? = nil,
        maxAgeMs: Int64? = nil,
        consistency: String? = nil
    ) async throws -> Int64 {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        if let maxLen { opts["max_len"] = .int(maxLen) }
        if let maxAgeMs { opts["max_age_ms"] = .int(maxAgeMs) }
        return try expectInt(await call("stream.trim", path: path, opts: opts.isEmpty ? nil : opts), op: "stream.trim")
    }

    @discardableResult
    func streamGroupCreate(
        _ path: String,
        group: String,
        start: String = "$",
        mkstream: Bool = true,
        consistency: String? = nil
    ) async throws -> Bool {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["group"] = .string(group)
        opts["start"] = .string(start)
        if !mkstream { opts["mkstream"] = .bool(false) }
        return try expectBool(await call("stream.group.create", path: path, opts: opts), op: "stream.group.create")
    }

    func streamGroupRead(
        _ path: String,
        group: String,
        consumer: String,
        count: Int64 = 10,
        consistency: String? = nil
    ) async throws -> [TremulaValue] {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["group"] = .string(group)
        opts["consumer"] = .string(consumer)
        opts["count"] = .int(count)
        return try expectArray(await call("stream.group.read", path: path, opts: opts), op: "stream.group.read")
    }

    @discardableResult
    func streamGroupAck(
        _ path: String,
        group: String,
        ids: [String],
        consistency: String? = nil
    ) async throws -> Int64 {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["group"] = .string(group)
        return try expectInt(await call("stream.group.ack", path: path, value: .array(ids.map { .string($0) }), opts: opts), op: "stream.group.ack")
    }

    func streamGroupPending(
        _ path: String,
        group: String,
        consumer: String? = nil,
        consistency: String? = nil
    ) async throws -> [TremulaValue] {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["group"] = .string(group)
        if let consumer { opts["consumer"] = .string(consumer) }
        return try expectArray(await call("stream.group.pending", path: path, opts: opts), op: "stream.group.pending")
    }

    // MARK: - Bloom Filters, HyperLogLog, Time Series, Bitmaps

    @discardableResult
    func bloomAdd(
        _ path: String,
        items: [TremulaValue],
        capacity: Int64? = nil,
        errorRate: Double? = nil,
        consistency: String? = nil
    ) async throws -> Int64 {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        if let capacity { opts["capacity"] = .int(capacity) }
        if let errorRate { opts["error_rate"] = .double(errorRate) }
        return try expectInt(await call("bloom.add", path: path, value: .array(items), opts: opts.isEmpty ? nil : opts), op: "bloom.add")
    }

    @discardableResult
    func bloomAdd(
        _ path: String,
        item: TremulaValue,
        capacity: Int64? = nil,
        errorRate: Double? = nil,
        consistency: String? = nil
    ) async throws -> Int64 {
        try await bloomAdd(path, items: [item], capacity: capacity, errorRate: errorRate, consistency: consistency)
    }

    func bloomExists(_ path: String, item: TremulaValue, consistency: String? = nil) async throws -> Bool {
        try expectBool(await call("bloom.exists", path: path, value: item, opts: Self.buildOpts(consistency: consistency)), op: "bloom.exists")
    }

    func bloomInfo(_ path: String, consistency: String? = nil) async throws -> [String: TremulaValue]? {
        let val = try await call("bloom.info", path: path, opts: Self.buildOpts(consistency: consistency))
        if val.isNull { return nil }
        return try expectMap(val, op: "bloom.info")
    }

    @discardableResult
    func hllAdd(_ path: String, items: [TremulaValue], consistency: String? = nil) async throws -> Bool {
        try expectBool(await call("hll.add", path: path, value: .array(items), opts: Self.buildOpts(consistency: consistency)), op: "hll.add")
    }

    func hllCount(_ path: String, consistency: String? = nil) async throws -> Int64 {
        try expectInt(await call("hll.count", path: path, opts: Self.buildOpts(consistency: consistency)), op: "hll.count")
    }

    @discardableResult
    func hllMerge(_ path: String, sources: [String], consistency: String? = nil) async throws -> Int64 {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["sources"] = .array(sources.map { .string($0) })
        return try expectInt(await call("hll.merge", path: path, opts: opts), op: "hll.merge")
    }

    @discardableResult
    func tsAdd(
        _ path: String,
        value: Double,
        timestampMs: Int64? = nil,
        maxLen: Int64? = nil,
        maxAgeMs: Int64? = nil,
        consistency: String? = nil
    ) async throws -> [TremulaValue] {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        if let timestampMs { opts["timestamp_ms"] = .int(timestampMs) }
        if let maxLen { opts["max_len"] = .int(maxLen) }
        if let maxAgeMs { opts["max_age_ms"] = .int(maxAgeMs) }
        return try expectArray(await call("ts.add", path: path, value: .double(value), opts: opts.isEmpty ? nil : opts), op: "ts.add")
    }

    func tsRange(
        _ path: String,
        fromMs: Int64? = nil,
        toMs: Int64? = nil,
        consistency: String? = nil
    ) async throws -> [TremulaValue] {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        if let fromMs { opts["from_ms"] = .int(fromMs) }
        if let toMs { opts["to_ms"] = .int(toMs) }
        return try expectArray(await call("ts.range", path: path, opts: opts.isEmpty ? nil : opts), op: "ts.range")
    }

    func tsLatest(_ path: String, consistency: String? = nil) async throws -> [TremulaValue]? {
        let val = try await call("ts.latest", path: path, opts: Self.buildOpts(consistency: consistency))
        if val.isNull { return nil }
        return try expectArray(val, op: "ts.latest")
    }

    func tsAggregate(
        _ path: String,
        agg: String = "avg",
        bucketMs: Int64,
        fromMs: Int64? = nil,
        toMs: Int64? = nil,
        consistency: String? = nil
    ) async throws -> [TremulaValue] {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["agg"] = .string(agg)
        opts["bucket_ms"] = .int(bucketMs)
        if let fromMs { opts["from_ms"] = .int(fromMs) }
        if let toMs { opts["to_ms"] = .int(toMs) }
        return try expectArray(await call("ts.aggregate", path: path, opts: opts), op: "ts.aggregate")
    }

    func tsLen(_ path: String, consistency: String? = nil) async throws -> Int64 {
        try expectInt(await call("ts.len", path: path, opts: Self.buildOpts(consistency: consistency)), op: "ts.len")
    }

    func bitGet(_ path: String, offset: Int64, consistency: String? = nil) async throws -> Int64 {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["offset"] = .int(offset)
        return try expectInt(await call("bit.get", path: path, opts: opts), op: "bit.get")
    }

    @discardableResult
    func bitSet(_ path: String, offset: Int64, value: Int64, consistency: String? = nil) async throws -> Int64 {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["offset"] = .int(offset)
        return try expectInt(await call("bit.set", path: path, value: .int(value), opts: opts), op: "bit.set")
    }

    func bitCount(
        _ path: String,
        start: Int64? = nil,
        end: Int64? = nil,
        consistency: String? = nil
    ) async throws -> Int64 {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        if let start { opts["start"] = .int(start) }
        if let end { opts["end"] = .int(end) }
        return try expectInt(await call("bit.count", path: path, opts: opts.isEmpty ? nil : opts), op: "bit.count")
    }

    @discardableResult
    func bitOp(
        _ path: String,
        op: String,
        sources: [String],
        consistency: String? = nil
    ) async throws -> Int64 {
        var opts = Self.buildOpts(consistency: consistency) ?? [:]
        opts["op"] = .string(op)
        opts["sources"] = .array(sources.map { .string($0) })
        return try expectInt(await call("bit.op", path: path, opts: opts), op: "bit.op")
    }

    // MARK: - Secondary Indexes

    @discardableResult
    func indexCreate(name: String, prefix: String, field: String) async throws -> [String: TremulaValue] {
        try expectMap(
            await call("index.create", path: prefix, opts: ["name": .string(name), "field": .string(field)]),
            op: "index.create"
        )
    }

    @discardableResult
    func indexDrop(name: String) async throws -> Bool {
        try expectBool(await call("index.drop", opts: ["name": .string(name)]), op: "index.drop")
    }

    func indexList() async throws -> [TremulaValue] {
        try expectArray(await call("index.list"), op: "index.list")
    }

    func indexQuery(
        name: String,
        value: TremulaValue,
        includeValues: Bool = false,
        consistency: String? = nil
    ) async throws -> TremulaValue {
        var opts: [String: TremulaValue] = Self.buildOpts(consistency: consistency) ?? [:]
        opts["name"] = .string(name)
        if includeValues {
            opts["include_values"] = .bool(true)
        }
        return try await call("index.query", value: value, opts: opts)
    }

    // MARK: - Methods, Gates and Plugins

    /// Calls the method of an object: `orders.1.pay` calls `pay` of the object at `orders.1`. What it changes is
    /// written as a whole, or not at all if it throws. It can't be in a `batch`.
    @discardableResult
    func callMethod(
        _ path: String,
        arguments: [String: TremulaValue]? = nil,
        consistency: String? = nil
    ) async throws -> TremulaValue {
        let value: TremulaValue? = arguments.map { .map($0) }
        return try await call("call", path: path, value: value, opts: Self.buildOpts(consistency: consistency))
    }

    /// Asks the gates about everything that is there already, at `path` or below, and returns how much of that they
    /// refuse, with some examples.
    func gateCheck(_ path: String = ".", examples: Int64 = 20) async throws -> [String: TremulaValue] {
        try expectMap(await call("gate.check", path: path, opts: ["examples": .int(examples)]), op: "gate.check")
    }

    /// Stores a WebAssembly component, or settings for one, and returns the hash that `pluginAttach` takes.
    @discardableResult
    func pluginPut(_ bytes: Data) async throws -> String {
        let stored = try await call("plugin.put", value: .bytes(bytes))
        return try expectString(stored["digest"] ?? .null, op: "plugin.put")
    }

    /// Attaches a component to the objects at `pattern`, or replaces the one with the same pattern and name. What isn't
    /// given stays as it is, also with a new component. An empty text for `settings` removes them.
    ///
    /// Returns once all nodes use it, which can take a minute and more. If it is a gate, everything that is there already
    /// is checked first. If any of that is refused, this throws an error with the code `INVALIDDATA` and changes nothing,
    /// unless `force` is set.
    ///
    /// - Parameters:
    ///   - component: The hash of a component from `pluginPut`.
    ///   - settings: The hash of its settings from `pluginPut`.
    ///   - report: Whether a gate only counts what it would refuse.
    ///   - instructions: How many instructions a call may take.
    ///   - isolated: Whether each call gets an instance of its own.
    ///   - force: Whether to go on although a gate refuses something that is there already.
    @discardableResult
    func pluginAttach(
        pattern: String,
        name: String,
        component: String? = nil,
        settings: String? = nil,
        report: Bool? = nil,
        instructions: Int64? = nil,
        isolated: Bool? = nil,
        force: Bool? = nil
    ) async throws -> [String: TremulaValue] {
        var opts: [String: TremulaValue] = ["pattern": .string(pattern), "name": .string(name)]
        if let component { opts["component"] = .string(component) }
        if let settings { opts["settings"] = .string(settings) }
        if let report { opts["mode"] = .string(report ? "report" : "enforce") }
        if let instructions { opts["instructions"] = .int(instructions) }
        if let isolated { opts["isolated"] = .bool(isolated) }
        if let force { opts["force"] = .bool(force) }
        return try expectMap(await call("plugin.attach", opts: opts), op: "plugin.attach")
    }

    /// Goes back to what there was before the last `pluginAttach`. Doing that twice undoes it, so it is never repeated
    /// automatically: if it fails without an answer, `pluginList` says what is attached now.
    @discardableResult
    func pluginRollBack(
        pattern: String,
        name: String,
        force: Bool? = nil
    ) async throws -> [String: TremulaValue] {
        var opts: [String: TremulaValue] = ["pattern": .string(pattern), "name": .string(name)]
        opts["former"] = .bool(true)
        if let force { opts["force"] = .bool(force) }
        return try expectMap(await call("plugin.attach", opts: opts), op: "plugin.attach")
    }

    @discardableResult
    func pluginDetach(pattern: String, name: String) async throws -> [String: TremulaValue] {
        let opts: [String: TremulaValue] = ["pattern": .string(pattern), "name": .string(name)]
        return try expectMap(await call("plugin.detach", opts: opts), op: "plugin.detach")
    }

    /// What is attached, and which nodes can use it.
    func pluginList() async throws -> [String: TremulaValue] {
        try expectMap(await call("plugin.list"), op: "plugin.list")
    }

    /// Deletes components and settings that aren't attached, and weren't until the last change. Returns their hashes.
    @discardableResult
    func pluginPrune() async throws -> [String] {
        let pruned = try await call("plugin.prune")
        let deleted = try expectArray(pruned["deleted"] ?? .null, op: "plugin.prune")
        return try deleted.map { try expectString($0, op: "plugin.prune") }
    }

    // MARK: - Shared Helpers

    static func buildOpts(
        ttlMs: Int64? = nil,
        ttlS: Int64? = nil,
        idleTtlMs: Int64? = nil,
        expiresAt: Date? = nil,
        nx: Bool = false,
        xx: Bool = false,
        keepTtl: Bool = false,
        ifVersion: Int64? = nil,
        consistency: String? = nil
    ) -> [String: TremulaValue]? {
        var opts = [String: TremulaValue]()
        if let consistency { opts["consistency"] = .string(consistency) }
        if let ttlMs { opts["ttl_ms"] = .int(ttlMs) }
        if let ttlS { opts["ttl_ms"] = .int(ttlS * 1000) }
        if let idleTtlMs { opts["idle_ttl_ms"] = .int(idleTtlMs) }
        if let expiresAt { opts["expires_at"] = .time(expiresAt) }
        if nx { opts["nx"] = .bool(true) }
        if xx { opts["xx"] = .bool(true) }
        if keepTtl { opts["keep_ttl"] = .bool(true) }
        if let ifVersion { opts["if_version"] = .int(ifVersion) }
        return opts.isEmpty ? nil : opts
    }

    private func expectBool(_ value: TremulaValue, op: String) throws -> Bool {
        guard let v = value.boolValue else {
            throw TremulaError.protocolError("Expected Bool response for \(op), got \(value)")
        }
        return v
    }

    private func expectInt(_ value: TremulaValue, op: String) throws -> Int64 {
        guard let v = value.intValue else {
            throw TremulaError.protocolError("Expected Int64 response for \(op), got \(value)")
        }
        return v
    }

    private func expectDouble(_ value: TremulaValue, op: String) throws -> Double {
        guard let v = value.doubleValue else {
            throw TremulaError.protocolError("Expected Double response for \(op), got \(value)")
        }
        return v
    }

    private func expectString(_ value: TremulaValue, op: String) throws -> String {
        guard let v = value.stringValue else {
            throw TremulaError.protocolError("Expected String response for \(op), got \(value)")
        }
        return v
    }

    private func expectArray(_ value: TremulaValue, op: String) throws -> [TremulaValue] {
        guard let v = value.arrayValue else {
            throw TremulaError.protocolError("Expected Array response for \(op), got \(value)")
        }
        return v
    }

    private func expectMap(_ value: TremulaValue, op: String) throws -> [String: TremulaValue] {
        guard let v = value.mapValue else {
            throw TremulaError.protocolError("Expected Map response for \(op), got \(value)")
        }
        return v
    }
}
