import Foundation

/// Whom a request is for. Its description doesn't say, so that logs don't either.
struct Identity: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let value: TremulaValue

    init(_ value: TremulaValue) throws {
        // Without an identity, no gate would be asked.
        guard !value.isNull else {
            throw TremulaError.protocolError("An identity can't be null")
        }
        self.value = value
    }

    /// The request of this identity, whatever `identity` it had before.
    func on(_ request: TremulaRequest) -> TremulaRequest {
        var identified = request
        identified.opts = (request.opts ?? [:]).merging(["identity": value]) { _, new in new }
        return identified
    }

    var description: String { "Identity" }
    var debugDescription: String { "Identity" }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// A `TremulaClient` on behalf of somebody who uses the application. Get one with `TremulaClient.withIdentity`.
///
/// Everything that it sends has the identity, which replaces an `identity` in the options of a single request. For a
/// `batch`, that is the batch as a whole, and the server refuses an identity of a request in it.
public struct IdentifiedTremulaClient: TremulaConnectionOperations {
    private let client: TremulaClient
    private let identity: Identity

    init(client: TremulaClient, identity: Identity) {
        self.client = client
        self.identity = identity
    }

    public func call(_ request: TremulaRequest) async throws -> TremulaValue {
        try await client.call(identity.on(request))
    }

    public func call(
        _ request: TremulaRequest,
        forwarded: Bool = false,
        timeout: Duration? = nil
    ) async throws -> TremulaValue {
        try await client.call(identity.on(request), forwarded: forwarded, timeout: timeout)
    }

    public func call(
        _ op: String,
        path: String? = nil,
        value: TremulaValue? = nil,
        opts: [String: TremulaValue]? = nil,
        forwarded: Bool = false,
        timeout: Duration? = nil
    ) async throws -> TremulaValue {
        let request = TremulaRequest(op, path: path, value: value, opts: opts)
        return try await call(request, forwarded: forwarded, timeout: timeout)
    }

    /// Sends a fire-and-forget request with `NO_REPLY` flag and id `0`.
    public func sendNoReply(
        _ op: String,
        path: String? = nil,
        value: TremulaValue? = nil,
        opts: [String: TremulaValue]? = nil
    ) async throws {
        let request = TremulaRequest(op, path: path, value: value, opts: opts)
        try await client.sendNoReply(identity.on(request))
    }

    /// Sends requests pipelined on this connection in coalesced writes and returns responses in order.
    public func pipeline(_ requests: [TremulaRequest]) async throws -> [TremulaValue] {
        try await client.pipeline(requests.map { identity.on($0) })
    }

    /// Opens the subscription that `request` asks for.
    public func subscribe(_ request: TremulaRequest, bufferSize: Int = 64) async throws -> TremulaSubscription {
        try await client.subscribe(identity.on(request), bufferSize: bufferSize)
    }

    @discardableResult
    public func unsubscribe(_ subscription: TremulaSubscription) async throws -> Bool {
        try await client.unsubscribe(subscription)
    }
}

/// A `TremulaClusterClient` on behalf of somebody who uses the application. Get one with
/// `TremulaClusterClient.withIdentity`.
///
/// Everything that it sends has the identity, which replaces an `identity` in the options of a single request. For a
/// `batch`, that is the batch as a whole, and the server refuses an identity of a request in it.
public struct IdentifiedTremulaClusterClient: TremulaOperations {
    private let client: TremulaClusterClient
    private let identity: Identity

    init(client: TremulaClusterClient, identity: Identity) {
        self.client = client
        self.identity = identity
    }

    public func call(_ request: TremulaRequest) async throws -> TremulaValue {
        try await client.call(identity.on(request))
    }

    /// Sends requests in parallel to their owning nodes, like `TremulaClusterClient.pipeline`.
    public func pipeline(_ requests: [TremulaRequest]) async throws -> [TremulaValue] {
        try await client.pipeline(requests.map { identity.on($0) })
    }
}
