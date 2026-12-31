import Foundation

/// Native multiplexed async/await client for a single Tremula server connection.
///
/// A dedicated background reader demultiplexes out-of-order `Response`, `Error`, and `Push`
/// frames by request id so concurrent requests, pipelines, and live subscriptions share
/// a single TCP, TLS, or Unix domain socket connection.
public final class TremulaClient: TremulaOperations, @unchecked Sendable {
    public static let defaultPort = 7420
    public static let maxPipelineBatch = 16_384

    private enum PendingWaiter {
        case active(CheckedContinuation<Frame, Error>)
        case cancelled
    }

    private final class PipelineBatch: @unchecked Sendable {
        let baseId: UInt16
        let count: Int
        var frames: [Frame?]
        var remaining: Int
        var continuation: CheckedContinuation<[Frame], Error>?
        var completed = false

        init(baseId: UInt16, count: Int) {
            self.baseId = baseId
            self.count = count
            self.frames = Array(repeating: nil, count: count)
            self.remaining = count
        }

        func covers(_ id: UInt16) -> Bool {
            let delta = Int(id) - Int(baseId)
            return delta >= 0 && delta < count
        }

        func deliver(_ frame: Frame) -> (done: Bool, continuation: CheckedContinuation<[Frame], Error>?, frames: [Frame]?) {
            let index = Int(frame.id) - Int(baseId)
            frames[index] = frame
            remaining -= 1
            if remaining == 0 {
                completed = true
                let cont = continuation
                continuation = nil
                return (true, cont, frames.compactMap { $0 })
            }
            return (false, nil, nil)
        }
    }

    private let transport: TremulaTransport
    private let writeQueue = DispatchQueue(label: "tremula.client.write")
    private let stateLock = NSLock()

    private var nextId: Int = 1
    private var pending: [UInt16: PendingWaiter] = [:]
    private var batches: [PipelineBatch] = []
    private var subscriptions: [UInt16: TremulaSubscription] = [:]
    private var _isClosed: Bool = false
    private var closeReason: String?

    init(transport: TremulaTransport) {
        self.transport = transport
        let thread = Thread { [weak self] in
            self?.readerLoop()
        }
        thread.name = "tremula.client.reader"
        thread.start()
    }

    deinit {
        shutDown("Client deallocated")
    }

    /// Connects to a Tremula server over TCP or TLS, authenticating automatically if `token` is provided.
    public static func connect(
        host: String = "127.0.0.1",
        port: Int = defaultPort,
        token: String? = nil,
        tls: TLSConfiguration = .disabled,
        connectTimeout: Duration? = .seconds(5)
    ) async throws -> TremulaClient {
        let transport: TremulaTransport = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let t = try TransportFactory.connect(host: host, port: port, tls: tls, timeout: connectTimeout)
                    continuation.resume(returning: t)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        let client = TremulaClient(transport: transport)
        if let token {
            do {
                _ = try await client.call(TremulaRequest("auth", value: .string(token)), timeout: connectTimeout)
            } catch {
                await client.close()
                throw error
            }
        }
        return client
    }

    /// Connects to a Tremula server over a Unix domain socket.
    public static func connectUnix(
        path: String,
        token: String? = nil
    ) async throws -> TremulaClient {
        let transport: TremulaTransport = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let t = try TransportFactory.connectUnix(path: path)
                    continuation.resume(returning: t)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        let client = TremulaClient(transport: transport)
        if let token {
            do {
                _ = try await client.auth(token)
            } catch {
                await client.close()
                throw error
            }
        }
        return client
    }

    public var isClosed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isClosed
    }

    public func close() async {
        shutDown("Client is closed")
    }

    /// Synchronously closes the underlying connection.
    public func closeSync() {
        shutDown("Client is closed")
    }

    // MARK: - Core Request / Response

    public func call(_ request: TremulaRequest) async throws -> TremulaValue {
        try await call(request, forwarded: false, timeout: nil)
    }

    public func call(
        _ op: String,
        path: String? = nil,
        value: TremulaValue? = nil,
        opts: [String: TremulaValue]? = nil,
        forwarded: Bool = false,
        timeout: Duration? = nil
    ) async throws -> TremulaValue {
        try await call(TremulaRequest(op, path: path, value: value, opts: opts), forwarded: forwarded, timeout: timeout)
    }

    /// Sends a command using a pre-compiled binary path plan (`"PI"`) or prepared path handle (`"PH"`).
    public func call(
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

    public func call(
        _ request: TremulaRequest,
        forwarded: Bool = false,
        timeout: Duration? = nil
    ) async throws -> TremulaValue {
        let flags: FrameFlags = forwarded ? .forwarded : .none
        let frame = try await sendAndAwaitSingle(request: request, flags: flags, timeout: timeout)
        return try unwrapFrame(frame)
    }

    /// Prepares a path template on this connection and returns its 6-byte `"PH"` handle.
    public func preparePath(_ path: String) async throws -> Data {
        let result = try await call("path.prepare", path: path)
        guard let bytes = result.bytesValue else {
            throw TremulaError.protocolError("Expected bytes handle from path.prepare, got \(result)")
        }
        return bytes
    }

    /// Sends a fire-and-forget request with `NO_REPLY` flag and id `0`.
    public func sendNoReply(
        _ op: String,
        path: String? = nil,
        value: TremulaValue? = nil,
        opts: [String: TremulaValue]? = nil
    ) async throws {
        let (closed, reason) = stateLock.withLock { (_isClosed, closeReason) }
        if closed {
            throw TremulaError.io(reason ?? "Connection closed")
        }
        let req = TremulaRequest(op, path: path, value: value, opts: opts)
        let data = try encodeFrames(baseId: Frame.connectionId, flags: .noReply, requests: [req])
        try await writeData(data)
    }

    /// Sends requests pipelined on this connection in coalesced writes and returns responses in order.
    public func pipeline(_ requests: [TremulaRequest]) async throws -> [TremulaValue] {
        guard !requests.isEmpty else { return [] }
        var results = [TremulaValue]()
        results.reserveCapacity(requests.count)

        var offset = 0
        while offset < requests.count {
            let count = min(TremulaClient.maxPipelineBatch, requests.count - offset)
            let slice = Array(requests[offset..<(offset + count)])
            let frames: [Frame]
            do {
                frames = try await runPipelineBatch(slice)
            } catch let error as TremulaError {
                throw error.unlessSent(offset > 0)
            }
            for frame in frames {
                results.append(try unwrapFrame(frame))
            }
            offset += count
        }
        return results
    }

    /// Like `pipeline`, with the outcome of each request. Throws only if there is no answer to any of them.
    func pipelineEach(_ requests: [TremulaRequest]) async throws -> [Result<TremulaValue, any Error>] {
        var results = [Result<TremulaValue, any Error>]()
        results.reserveCapacity(requests.count)
        while results.count < requests.count {
            let rest = requests[results.count...]
            do {
                let frames = try await runPipelineBatch(Array(rest.prefix(TremulaClient.maxPipelineBatch)))
                for frame in frames {
                    results.append(Result { try unwrapFrame(frame) })
                }
            } catch {
                if results.isEmpty { throw error }
                for _ in rest {
                    results.append(.failure(error))
                }
            }
        }
        return results
    }

    // MARK: - Binary Path Convenience Overloads

    public func get(planBytes: Data, params: [TremulaValue]? = nil, consistency: String? = nil) async throws -> TremulaValue {
        try await call("get", planBytes: planBytes, opts: Self.buildOpts(consistency: consistency), params: params)
    }

    @discardableResult
    public func set(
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
    public func del(planBytes: Data, params: [TremulaValue]? = nil, consistency: String? = nil) async throws -> Int64 {
        let val = try await call("del", planBytes: planBytes, opts: Self.buildOpts(consistency: consistency), params: params)
        guard let i = val.intValue else {
            throw TremulaError.protocolError("Expected Int64 response for del, got \(val)")
        }
        return i
    }

    public func exists(planBytes: Data, params: [TremulaValue]? = nil, consistency: String? = nil) async throws -> Bool {
        let val = try await call("exists", planBytes: planBytes, opts: Self.buildOpts(consistency: consistency), params: params)
        guard let b = val.boolValue else {
            throw TremulaError.protocolError("Expected Bool response for exists, got \(val)")
        }
        return b
    }

    @discardableResult
    public func incr(planBytes: Data, delta: Int64 = 1, params: [TremulaValue]? = nil, consistency: String? = nil) async throws -> Int64 {
        let v: TremulaValue? = (delta == 1) ? nil : .int(delta)
        let val = try await call("incr", planBytes: planBytes, value: v, opts: Self.buildOpts(consistency: consistency), params: params)
        guard let i = val.intValue else {
            throw TremulaError.protocolError("Expected Int64 response for incr, got \(val)")
        }
        return i
    }

    // MARK: - Live Push Subscriptions

    public func watch(_ path: String = ".", bufferSize: Int = 64) async throws -> TremulaSubscription {
        try await subscribe(TremulaRequest("watch", path: path), bufferSize: bufferSize)
    }

    public func streamFollow(_ path: String, after: String = "$", bufferSize: Int = 64) async throws -> TremulaSubscription {
        try await subscribe(TremulaRequest("stream.follow", path: path, opts: ["after": .string(after)]), bufferSize: bufferSize)
    }

    public func liveQuery(_ queryPath: String, bufferSize: Int = 64) async throws -> TremulaSubscription {
        try await subscribe(TremulaRequest("live_query", path: queryPath), bufferSize: bufferSize)
    }

    @discardableResult
    public func unsubscribe(_ subscription: TremulaSubscription) async throws -> Bool {
        let isActive = stateLock.withLock { subscriptions[subscription.id] === subscription }
        guard isActive else { return false }

        let result = try await call("unsubscribe", value: .int(Int64(subscription.id)))
        stateLock.withLock {
            if subscriptions[subscription.id] === subscription {
                subscriptions.removeValue(forKey: subscription.id)
            }
        }
        subscription.finish()
        return result.boolValue ?? false
    }

    private func subscribe(
        _ request: TremulaRequest,
        bufferSize: Int = 64,
        forwarded: Bool = false
    ) async throws -> TremulaSubscription {
        let flags: FrameFlags = forwarded ? .forwarded : .none
        let (id, subscription) = try registerSubscription(path: request.path ?? ".", bufferSize: bufferSize)
        do {
            let encoded = try encodeFrames(baseId: id, flags: flags, requests: [request])
            let frame = try await awaitRegisteredId(id, encodedRequest: encoded, timeout: nil)
            let ack = try unwrapFrame(frame)
            subscription.acknowledge(ack)
            return subscription
        } catch is CancellationError {
            // The server has it anyway. Its id stays taken until it's gone there, too.
            Task { _ = try? await self.unsubscribe(subscription) }
            subscription.finish()
            throw CancellationError()
        } catch {
            stateLock.withLock {
                if subscriptions[id] === subscription {
                    subscriptions.removeValue(forKey: id)
                }
            }
            subscription.finish()
            throw error
        }
    }

    // MARK: - Internal Multiplexer

    private func sendAndAwaitSingle(
        request: TremulaRequest,
        flags: FrameFlags,
        timeout: Duration?
    ) async throws -> Frame {
        let id = try registerSingle()
        let encoded: Data
        do {
            encoded = try encodeFrames(baseId: id, flags: flags, requests: [request])
        } catch {
            stateLock.withLock {
                _ = pending.removeValue(forKey: id)
            }
            throw error
        }
        return try await awaitRegisteredId(id, encodedRequest: encoded, timeout: timeout)
    }

    private func awaitRegisteredId(
        _ id: UInt16,
        encodedRequest: Data,
        timeout: Duration?
    ) async throws -> Frame {
        var timeoutTask: Task<Void, Never>?
        if let timeout {
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                self?.shutDown("No reply within \(timeout)")
            }
        }
        defer { timeoutTask?.cancel() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let closedReason: String? = stateLock.withLock {
                    if _isClosed {
                        let reason = closeReason ?? "Connection closed"
                        pending.removeValue(forKey: id)
                        return reason
                    }
                    pending[id] = .active(continuation)
                    return nil
                }
                if let closedReason {
                    continuation.resume(throwing: TremulaError.notSent(closedReason))
                    return
                }

                writeQueue.async { [weak self] in
                    guard let self else { return }
                    do {
                        try self.transport.writeAll(encodedRequest)
                    } catch {
                        // Frame may have been partially written; shut down connection so framing stays consistent.
                        self.shutDown(error.localizedDescription)
                    }
                }
            }
        } onCancel: {
            self.cancelPending(id: id)
        }
    }

    private func cancelPending(id: UInt16) {
        let cont: CheckedContinuation<Frame, Error>? = stateLock.withLock {
            guard case .active(let cont) = pending[id] else {
                return nil
            }
            // Keep id reserved until server's reply arrives so id is never reused prematurely.
            pending[id] = .cancelled
            return cont
        }
        cont?.resume(throwing: CancellationError())
    }

    private func runPipelineBatch(_ requests: [TremulaRequest]) async throws -> [Frame] {
        let count = requests.count
        let (baseId, batch) = try registerBatch(count: count)
        let encoded: Data
        do {
            encoded = try encodeFrames(baseId: baseId, flags: .none, requests: requests)
        } catch {
            stateLock.withLock {
                batches.removeAll { $0 === batch }
            }
            throw error
        }

        return try await withCheckedThrowingContinuation { continuation in
            enum BatchState {
                case closed(String)
                case alreadyDone([Frame])
                case waiting
            }
            let state: BatchState = stateLock.withLock {
                if _isClosed {
                    let reason = closeReason ?? "Connection closed"
                    batches.removeAll { $0 === batch }
                    return .closed(reason)
                }
                if batch.completed {
                    return .alreadyDone(batch.frames.compactMap { $0 })
                }
                batch.continuation = continuation
                return .waiting
            }
            switch state {
            case .closed(let reason):
                continuation.resume(throwing: TremulaError.notSent(reason))
                return
            case .alreadyDone(let frames):
                continuation.resume(returning: frames)
                return
            case .waiting:
                break
            }

            writeQueue.async { [weak self] in
                guard let self else { return }
                do {
                    try self.transport.writeAll(encoded)
                } catch {
                    self.shutDown("Pipeline was interrupted: \(error)")
                }
            }
        }
    }

    private func writeData(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writeQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: TremulaError.io("Client deallocated"))
                    return
                }
                do {
                    try self.transport.writeAll(data)
                    continuation.resume()
                } catch {
                    self.shutDown("Write failed: \(error)")
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func encodeFrames(baseId: UInt16, flags: FrameFlags, requests: [TremulaRequest]) throws -> Data {
        var buffer = [UInt8]()
        buffer.reserveCapacity(requests.count * 48)
        var currentId = baseId
        for req in requests {
            var payloadBytes = [UInt8]()
            payloadBytes.reserveCapacity(40)
            req.encodePayload(into: &payloadBytes)
            let frame = Frame(type: .request, flags: flags, id: currentId, payload: Data(payloadBytes))
            try frame.encode(into: &buffer)
            if currentId != Frame.connectionId {
                currentId &+= 1
            }
        }
        return Data(buffer)
    }

    private func registerSingle() throws -> UInt16 {
        stateLock.lock()
        defer { stateLock.unlock() }
        let id = try allocateIdsLocked(count: 1)
        // Reserve id immediately before releasing lock; continuation is installed in awaitRegisteredId.
        pending[id] = .cancelled
        return id
    }

    private func registerSubscription(path: String, bufferSize: Int) throws -> (UInt16, TremulaSubscription) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let id = try allocateIdsLocked(count: 1)
        let sub = TremulaSubscription(id: id, path: path, capacity: bufferSize)
        pending[id] = .cancelled
        subscriptions[id] = sub
        return (id, sub)
    }

    private func registerBatch(count: Int) throws -> (UInt16, PipelineBatch) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let baseId = try allocateIdsLocked(count: count)
        let batch = PipelineBatch(baseId: baseId, count: count)
        batches.append(batch)
        return (baseId, batch)
    }

    private func allocateIdsLocked(count: Int) throws -> UInt16 {
        if _isClosed {
            throw TremulaError.notSent(closeReason ?? "Connection closed")
        }
        var base = nextId
        var wrapped = false
        while true {
            if base + count - 1 > Int(UInt16.max) {
                if wrapped {
                    throw TremulaError.protocolError("No free request ids on this connection")
                }
                wrapped = true
                base = 1
            }
            if let busy = highestIdInUseLocked(base: base, count: count) {
                base = busy + 1
            } else {
                break
            }
        }
        nextId = base + count
        return UInt16(base)
    }

    private func highestIdInUseLocked(base: Int, count: Int) -> Int? {
        let last = base + count - 1
        var highest: Int?
        if count == 1 {
            let id = UInt16(base)
            if pending[id] != nil || subscriptions[id] != nil {
                highest = base
            }
        } else {
            for used in pending.keys {
                let u = Int(used)
                if u >= base && u <= last {
                    highest = max(highest ?? 0, u)
                }
            }
            for used in subscriptions.keys {
                let u = Int(used)
                if u >= base && u <= last {
                    highest = max(highest ?? 0, u)
                }
            }
        }
        for batch in batches {
            let batchStart = Int(batch.baseId)
            let batchLast = batchStart + batch.count - 1
            if batchStart <= last && batchLast >= base {
                highest = max(highest ?? 0, batchLast)
            }
        }
        return highest
    }

    private func readerLoop() {
        let reader = BufferedFrameReader(transport: transport)
        while true {
            stateLock.lock()
            let closed = _isClosed
            stateLock.unlock()
            if closed { return }

            do {
                let frame = try reader.readFrame()
                switch frame.type {
                case .response, .error:
                    if frame.id == Frame.connectionId {
                        let detail: String
                        if let serverErr = try? CBOR.decodeError(frame.payload) {
                            detail = serverErr.description
                        } else {
                            detail = "Connection-level error"
                        }
                        shutDown("Server closed the connection: \(detail)")
                        return
                    }
                    deliverReply(frame)
                case .push:
                    try deliverPush(frame)
                case .request:
                    shutDown("Unexpected Request frame from server")
                    return
                }
            } catch {
                shutDown("\(error)")
                return
            }
        }
    }

    private func deliverReply(_ frame: Frame) {
        var singleCont: CheckedContinuation<Frame, Error>?
        var batchCont: CheckedContinuation<[Frame], Error>?
        var batchFrames: [Frame]?

        stateLock.lock()
        if let waiter = pending.removeValue(forKey: frame.id) {
            if case .active(let cont) = waiter {
                singleCont = cont
            }
        } else if let idx = batches.firstIndex(where: { $0.covers(frame.id) }) {
            let batch = batches[idx]
            let result = batch.deliver(frame)
            if result.done {
                batches.remove(at: idx)
                batchCont = result.continuation
                batchFrames = result.frames
            }
        }
        stateLock.unlock()

        if let singleCont {
            singleCont.resume(returning: frame)
        } else if let batchCont, let batchFrames {
            batchCont.resume(returning: batchFrames)
        }
    }

    private func deliverPush(_ frame: Frame) throws {
        let isEnd = frame.flags.contains(.endOfStream)
        stateLock.lock()
        let sub: TremulaSubscription?
        if isEnd {
            sub = subscriptions.removeValue(forKey: frame.id)
        } else {
            sub = subscriptions[frame.id]
        }
        stateLock.unlock()

        guard let sub else { return }

        let event = try CBOR.decode(frame.payload)
        let delivered = sub.deliver(event)
        if isEnd {
            sub.finish()
        } else if !delivered {
            Task { [weak self] in
                _ = try? await self?.unsubscribe(sub)
            }
        }
    }

    private func unwrapFrame(_ frame: Frame) throws -> TremulaValue {
        if frame.type == .error {
            throw try CBOR.decodeError(frame.payload)
        }
        return try CBOR.decode(frame.payload)
    }

    private func shutDown(_ reason: String) {
        var singleWaiters = [CheckedContinuation<Frame, Error>]()
        var batchWaiters = [CheckedContinuation<[Frame], Error>]()
        var subs = [TremulaSubscription]()

        stateLock.lock()
        if _isClosed {
            stateLock.unlock()
            return
        }
        _isClosed = true
        closeReason = reason
        for waiter in pending.values {
            if case .active(let cont) = waiter {
                singleWaiters.append(cont)
            }
        }
        pending.removeAll()
        for batch in batches {
            if let cont = batch.continuation {
                batchWaiters.append(cont)
                batch.continuation = nil
            }
        }
        batches.removeAll()
        subs.append(contentsOf: subscriptions.values)
        subscriptions.removeAll()
        stateLock.unlock()

        transport.close()

        let error = TremulaError.io(reason)
        for cont in singleWaiters {
            cont.resume(throwing: error)
        }
        for cont in batchWaiters {
            cont.resume(throwing: error)
        }
        for sub in subs {
            sub.finish()
        }
    }
}
