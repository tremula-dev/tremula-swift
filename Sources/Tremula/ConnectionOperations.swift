import Foundation

/// What a single connection can do besides `TremulaOperations`: compiled paths, and subscriptions. Shared by
/// `TremulaClient` and what its `withIdentity` returns.
public protocol TremulaConnectionOperations: TremulaOperations {
    func call(_ request: TremulaRequest, forwarded: Bool, timeout: Duration?) async throws -> TremulaValue
    func subscribe(_ request: TremulaRequest, bufferSize: Int) async throws -> TremulaSubscription
}

public extension TremulaConnectionOperations {
    /// Sends a command using a pre-compiled binary path plan (`"PI"`) or prepared path handle (`"PH"`).
    func call(
        _ op: String,
        planBytes: Data,
        value: TremulaValue? = nil,
        opts: [String: TremulaValue]? = nil,
        params: [TremulaValue]? = nil,
        forwarded: Bool = false,
        timeout: Duration? = nil
    ) async throws -> TremulaValue {
        var mergedOpts = opts
        if let params {
            var m = mergedOpts ?? [:]
            m["params"] = .array(params)
            mergedOpts = m
        }
        let req = TremulaRequest(op, value: value, opts: mergedOpts, planBytes: planBytes)
        return try await call(req, forwarded: forwarded, timeout: timeout)
    }

    /// Prepares a path template on this connection and returns its 6-byte `"PH"` handle.
    func preparePath(_ path: String) async throws -> Data {
        let result = try await call("path.prepare", path: path)
        guard let bytes = result.bytesValue else {
            throw TremulaError.protocolError("Expected bytes handle from path.prepare, got \(result)")
        }
        return bytes
    }

    /// Like `preparePath(_:)`, for a binary path plan (`"PI"`).
    func preparePath(planBytes: Data) async throws -> Data {
        let result = try await call("path.prepare", planBytes: planBytes)
        guard let bytes = result.bytesValue else {
            throw TremulaError.protocolError("Expected bytes handle from path.prepare, got \(result)")
        }
        return bytes
    }

    // MARK: - Binary Path Convenience Overloads

    func get(planBytes: Data, params: [TremulaValue]? = nil, consistency: String? = nil) async throws -> TremulaValue {
        try await call("get", planBytes: planBytes, opts: Self.buildOpts(consistency: consistency), params: params)
    }

    @discardableResult
    func set(
        planBytes: Data,
        value: TremulaValue,
        params: [TremulaValue]? = nil,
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
        let val = try await call("set", planBytes: planBytes, value: value, opts: opts, params: params)
        guard let b = val.boolValue else {
            throw TremulaError.protocolError("Expected Bool response for set, got \(val)")
        }
        return b
    }

    @discardableResult
    func del(planBytes: Data, params: [TremulaValue]? = nil, consistency: String? = nil) async throws -> Int64 {
        let val = try await call("del", planBytes: planBytes, opts: Self.buildOpts(consistency: consistency), params: params)
        guard let i = val.intValue else {
            throw TremulaError.protocolError("Expected Int64 response for del, got \(val)")
        }
        return i
    }

    func exists(planBytes: Data, params: [TremulaValue]? = nil, consistency: String? = nil) async throws -> Bool {
        let val = try await call("exists", planBytes: planBytes, opts: Self.buildOpts(consistency: consistency), params: params)
        guard let b = val.boolValue else {
            throw TremulaError.protocolError("Expected Bool response for exists, got \(val)")
        }
        return b
    }

    @discardableResult
    func incr(planBytes: Data, delta: Int64 = 1, params: [TremulaValue]? = nil, consistency: String? = nil) async throws -> Int64 {
        let v: TremulaValue? = (delta == 1) ? nil : .int(delta)
        let val = try await call("incr", planBytes: planBytes, value: v, opts: Self.buildOpts(consistency: consistency), params: params)
        guard let i = val.intValue else {
            throw TremulaError.protocolError("Expected Int64 response for incr, got \(val)")
        }
        return i
    }

    // MARK: - Live Push Subscriptions

    func watch(_ path: String = ".", bufferSize: Int = 64) async throws -> TremulaSubscription {
        try await subscribe(TremulaRequest("watch", path: path), bufferSize: bufferSize)
    }

    func streamFollow(_ path: String, after: String = "$", bufferSize: Int = 64) async throws -> TremulaSubscription {
        try await subscribe(TremulaRequest("stream.follow", path: path, opts: ["after": .string(after)]), bufferSize: bufferSize)
    }

    func liveQuery(_ queryPath: String, bufferSize: Int = 64) async throws -> TremulaSubscription {
        try await subscribe(TremulaRequest("live_query", path: queryPath), bufferSize: bufferSize)
    }
}
