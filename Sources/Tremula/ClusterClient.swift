import Foundation

/// Describes a node in a Tremula cluster as reported by `cluster.topology`.
public struct ClusterNodeInfo: Sendable, Hashable {
    public let id: String
    public let name: String
    public let host: String
    public let port: Int
    public let tlsName: String?
    public let leaving: Bool
    public let suspended: Bool
    public let version: String?
    public let formats: ClosedRange<Int>?

    public init(
        id: String,
        name: String,
        host: String,
        port: Int,
        tlsName: String? = nil,
        leaving: Bool = false,
        suspended: Bool = false,
        version: String? = nil,
        formats: ClosedRange<Int>? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.tlsName = tlsName
        self.leaving = leaving
        self.suspended = suspended
        self.version = version
        self.formats = formats
    }

    static func fromValue(id: String, value: TremulaValue) throws -> ClusterNodeInfo {
        guard let map = value.mapValue,
              let name = map["name"]?.stringValue,
              let host = map["host"]?.stringValue,
              let port = map["port"]?.intValue
        else {
            throw TremulaError.protocolError("Invalid node entry for \(id) in cluster.topology")
        }
        let tlsName = map["tls_name"]?.stringValue
        let leaving = map["leaving"]?.boolValue ?? false
        let suspended = map["suspended"]?.boolValue ?? false
        let version = map["version"]?.stringValue
        var formats: ClosedRange<Int>?
        if let arr = map["formats"]?.arrayValue, arr.count == 2,
           let lo = arr[0].intValue, let hi = arr[1].intValue, lo <= hi {
            formats = Int(lo)...Int(hi)
        }
        return ClusterNodeInfo(
            id: id,
            name: name,
            host: host,
            port: Int(port),
            tlsName: tlsName,
            leaving: leaving,
            suspended: suspended,
            version: version,
            formats: formats
        )
    }
}

/// Primary and in-sync copy node ids for a single cluster slot.
public struct SlotPlacement: Sendable, Equatable {
    public let primary: String?
    public let copies: [String]

    public init(primary: String?, copies: [String]) {
        self.primary = primary
        self.copies = copies
    }
}

/// Topology-aware async client for Tremula clusters.
///
/// Discovers cluster topology via `cluster.topology`, routes writes directly to slot primaries
/// and eventual reads to primaries or in-sync replicas, preserves 1,500 ms read-your-writes
/// stickiness per slot, and attaches per-slot idempotent `write_id`s to safely retry writes
/// across `TRYAGAIN` errors and node failures.
public final class TremulaClusterClient: TremulaOperations, @unchecked Sendable {
    public static let readYourWritesMs: Int64 = 1_500
    public static let readAttempts = 8
    private static let patienceMs: Int64 = 30
    private static let watchMs: Int64 = 10
    private static let maxRefreshBackoffMs: Int64 = 1_000
    private static let avoidMs: Int64 = 1_000
    private static let hedgeDelay: Duration = .milliseconds(25)
    private static let topologyTimeout: Duration = .seconds(5)

    private struct TopologySnapshot: Sendable {
        let epoch: Int64
        let router: ShardRouter
        let nodes: [String: ClusterNodeInfo]
        let nodeList: [ClusterNodeInfo]
        let slots: [SlotPlacement]
    }

    private let seeds: [(host: String, port: Int)]
    private let token: String?
    private let tls: TLSConfiguration
    private let writeTimeout: Duration?
    private let runId: String
    private let peerPool: PeerPool

    private let lock = NSLock()
    private var snapshot: TopologySnapshot
    private var lastWrittenMs: [Int64] = []
    private var failedAtMs: [String: Int64] = [:]
    private var slotWriteIds: [WriteIds?] = []
    private let nilWriteIds: WriteIds
    private var _isClosed = false

    // Coalesced topology refresh
    private var activeRefreshTask: Task<Void, Never>?

    // In-flight request tracker for background topology watcher
    private var nextInFlightToken: UInt64 = 0
    private var inFlightSinceMs: [UInt64: Int64] = [:]
    private var watcherTask: Task<Void, Never>?

    private init(
        seeds: [(host: String, port: Int)],
        token: String?,
        tls: TLSConfiguration,
        writeTimeout: Duration?
    ) {
        self.seeds = seeds
        self.token = token
        self.tls = tls
        self.writeTimeout = writeTimeout
        self.runId = WriteIds.randomHex(byteCount: 8)
        self.nilWriteIds = WriteIds(session: "\(runId).all")
        self.peerPool = PeerPool(token: token, tls: tls)
        self.snapshot = TopologySnapshot(
            epoch: 0,
            router: ShardRouter(slotCount: 1),
            nodes: [:],
            nodeList: [],
            slots: []
        )
    }

    deinit {
        closeSync()
    }

    /// Connects to a Tremula cluster using one or more seed `(host, port)` addresses.
    public static func connect(
        seeds: [(String, Int)],
        token: String? = nil,
        tls: TLSConfiguration = .disabled,
        writeTimeout: Duration? = nil
    ) async throws -> TremulaClusterClient {
        guard !seeds.isEmpty else {
            throw TremulaError.protocolError("TremulaClusterClient requires at least one seed address")
        }
        let client = TremulaClusterClient(
            seeds: seeds.map { (host: $0.0, port: $0.1) },
            token: token,
            tls: tls,
            writeTimeout: writeTimeout
        )
        do {
            try await client.refresh()
        } catch {
            await client.close()
            throw error
        }
        return client
    }

    /// Convenience initializer for a single seed address.
    public static func connect(
        host: String,
        port: Int = TremulaClient.defaultPort,
        token: String? = nil,
        tls: TLSConfiguration = .disabled,
        writeTimeout: Duration? = nil
    ) async throws -> TremulaClusterClient {
        try await connect(seeds: [(host, port)], token: token, tls: tls, writeTimeout: writeTimeout)
    }

    /// This client on behalf of somebody who uses the application, such as `["user": 17]`. What that means is up to the
    /// gates (see `guides/GATES.md` of the server). It uses the same connections, and can't close them.
    ///
    /// Throws if `identity` is null: a request without one is from the application itself, which may do everything
    /// that its token allows.
    public func withIdentity(_ identity: TremulaValue) throws -> IdentifiedTremulaClusterClient {
        IdentifiedTremulaClusterClient(client: self, identity: try Identity(identity))
    }

    /// Like `withIdentity(_:)`, for anything that can be encoded.
    public func withIdentity<T: Encodable>(encodable identity: T) throws -> IdentifiedTremulaClusterClient {
        try withIdentity(TremulaEncoder().encode(identity))
    }

    /// Current cached cluster topology epoch.
    public var epoch: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return snapshot.epoch
    }

    /// Current shard router derived from cluster topology.
    public var router: ShardRouter {
        lock.lock()
        defer { lock.unlock() }
        return snapshot.router
    }

    /// Known active (non-suspended) cluster nodes.
    public var nodes: [ClusterNodeInfo] {
        lock.lock()
        defer { lock.unlock() }
        return snapshot.nodeList
    }

    private var isClosed: Bool {
        lock.withLock { _isClosed }
    }

    /// Closes all peer connections and stops background monitoring.
    public func close() async {
        closeSync()
    }

    public func closeSync() {
        lock.lock()
        if _isClosed {
            lock.unlock()
            return
        }
        _isClosed = true
        let wt = watcherTask
        watcherTask = nil
        let rt = activeRefreshTask
        activeRefreshTask = nil
        lock.unlock()

        wt?.cancel()
        rt?.cancel()
        peerPool.closeAll()
    }

    /// Queries cluster nodes and seeds (hedging every 25ms) for the latest `cluster.topology`.
    public func refresh() async throws {
        if isClosed {
            throw TremulaError.notSent("Cluster client is closed")
        }
        let now = monotonicMs()
        let (currentNodes, currentFailed) = lock.withLock {
            (snapshot.nodeList, failedAtMs)
        }

        var good = [ClusterNodeInfo]()
        var bad = [ClusterNodeInfo]()
        for node in currentNodes.shuffled() {
            if let failedAt = currentFailed[node.id], now - failedAt < TremulaClusterClient.avoidMs {
                bad.append(node)
            } else {
                good.append(node)
            }
        }
        var candidates = good + bad
        for seed in seeds {
            candidates.append(ClusterNodeInfo(
                id: "seed \(seed.host):\(seed.port)",
                name: seed.host,
                host: seed.host,
                port: seed.port
            ))
        }

        enum RefreshEvent: Sendable {
            case reply(Result<[String: TremulaValue], Error>)
            case hedgeTick
        }

        var lastError: Error?
        let topology: [String: TremulaValue]? = await withTaskGroup(of: RefreshEvent.self) { group in
            var nextIdx = 0
            var inFlight = 0
            var timerScheduled = false

            func launchNext() {
                guard nextIdx < candidates.count else { return }
                let candidate = candidates[nextIdx]
                nextIdx += 1
                inFlight += 1
                group.addTask { [peerPool] in
                    do {
                        let client = try await peerPool.get(candidate)
                        let val = try await client.call(
                            TremulaRequest("cluster.topology"),
                            timeout: TremulaClusterClient.topologyTimeout
                        )
                        guard let map = val.mapValue else {
                            return .reply(.failure(TremulaError.protocolError("Invalid cluster.topology response")))
                        }
                        return .reply(.success(map))
                    } catch {
                        return .reply(.failure(error))
                    }
                }
                if nextIdx < candidates.count && !timerScheduled {
                    timerScheduled = true
                    group.addTask {
                        try? await Task.sleep(for: TremulaClusterClient.hedgeDelay)
                        return .hedgeTick
                    }
                }
            }

            launchNext()

            while let event = await group.next() {
                switch event {
                case .reply(.success(let map)):
                    group.cancelAll()
                    return map
                case .reply(.failure(let err)):
                    lastError = err
                    inFlight -= 1
                    if inFlight == 0 && nextIdx < candidates.count {
                        launchNext()
                    }
                case .hedgeTick:
                    timerScheduled = false
                    if nextIdx < candidates.count {
                        launchNext()
                    }
                }
            }
            return nil
        }

        guard let topology else {
            throw lastError ?? TremulaError.io("Unable to reach any cluster node")
        }
        try applyTopology(topology)
    }

    // MARK: - Core Operations

    public func call(_ request: TremulaRequest) async throws -> TremulaValue {
        if TremulaCommands.isWrite(request) {
            return try await executeWrite(request)
        }

        var attempts = 0
        var maybeSent = false
        while true {
            attempts += 1
            do {
                let snap = currentSnapshot()
                let slot = slotOf(request, router: snap.router)
                let node = try selectTarget(snap: snap, request: request, slot: slot, isWrite: false)
                return try await sendTo(node, maybeSent: &maybeSent) { client in
                    try await client.call(request)
                }
            } catch let err as TremulaError {
                let isFinal = maybeSent && TremulaCommands.isRollBack(request)
                guard err.isRetryable, !isFinal, attempts < TremulaClusterClient.readAttempts, !isClosed else {
                    throw err.unlessSent(maybeSent)
                }
            } catch {
                throw error
            }
            try await tryElsewhere(attempts: attempts)
        }
    }

    /// Sends requests in parallel to their owning nodes, preserving per-slot ordering and
    /// retrying failed groups across topology changes with idempotent `write_id`s.
    public func pipeline(_ requests: [TremulaRequest]) async throws -> [TremulaValue] {
        guard !requests.isEmpty else { return [] }
        var results = Array(repeating: TremulaValue.null, count: requests.count)

        let initialSnap = currentSnapshot()
        let initialSlots = requests.map { slotOf($0, router: initialSnap.router) }
        var remaining = Array(0..<requests.count)

        return try await withWriteIds(requests: requests, slots: initialSlots) { identified in
            var maybeSent = false
            // Thrown once the other requests are done.
            var pluginError: (any Error)?
            do {
                try await repeatUntilDone(maybeSent: &maybeSent) { maybeSent in
                    let cur = self.currentSnapshot()
                    let curSlots = (cur.router == initialSnap.router)
                        ? initialSlots
                        : requests.map { self.slotOf($0, router: cur.router) }
                    try await self.runGroups(
                        snap: cur,
                        requests: identified,
                        slots: curSlots,
                        indices: &remaining,
                        results: &results,
                        maybeSent: &maybeSent,
                        pluginError: &pluginError
                    )
                }
            } catch {
                throw pluginError ?? (error as? FinalError)?.error ?? error
            }
            if let pluginError {
                throw pluginError
            }
            return results
        }
    }

    // MARK: - Write Execution & Retries

    private func executeWrite(_ request: TremulaRequest) async throws -> TremulaValue {
        let initialSnap = currentSnapshot()
        let initialSlot = slotOf(request, router: initialSnap.router)

        return try await withWriteIds(requests: [request], slots: [initialSlot]) { identified in
            let identifiedReq = identified[0]
            var result: TremulaValue = .null
            var maybeSent = false
            try await repeatUntilDone(maybeSent: &maybeSent) { maybeSent in
                let cur = self.currentSnapshot()
                let curSlot = (cur.router == initialSnap.router)
                    ? initialSlot
                    : self.slotOf(request, router: cur.router)
                let node = try self.selectTarget(snap: cur, request: request, slot: curSlot, isWrite: true)
                let value = try await self.sendTo(node, maybeSent: &maybeSent) { client in
                    try await client.call(identifiedReq)
                }
                if let curSlot {
                    self.markWritten(slot: curSlot, at: self.monotonicMs())
                }
                result = value
            }
            return result
        }
    }

    /// Isn't repeated, although it may be temporary.
    private struct FinalError: Error {
        let error: any Error
    }

    /// What became of the requests that one node got.
    private struct GroupOutcome: Sendable {
        let indices: [Int]
        /// Fails as a whole if there is no answer to any of them.
        let results: Result<[Result<TremulaValue, any Error>], any Error>
        let maybeSent: Bool
    }

    private func runGroup(_ node: ClusterNodeInfo, indices: [Int], requests: [TremulaRequest]) async -> GroupOutcome {
        let batch = indices.map { requests[$0] }
        var maybeSent = false
        do {
            let results = try await sendTo(node, maybeSent: &maybeSent) { client in
                try await client.pipelineEach(batch)
            }
            return GroupOutcome(indices: indices, results: .success(results), maybeSent: maybeSent)
        } catch {
            return GroupOutcome(indices: indices, results: .failure(error), maybeSent: maybeSent)
        }
    }

    /// Throws if something has to be repeated. Only that is left in `indices` then.
    ///
    /// Changes of plugins are never repeated once they may have been sent, because one that failed could undo another
    /// one behind it that didn't. Whatever their answer is, it stays: an error goes to `pluginError`.
    private func runGroups(
        snap: TopologySnapshot,
        requests: [TremulaRequest],
        slots: [Int?],
        indices: inout [Int],
        results: inout [TremulaValue],
        maybeSent: inout Bool,
        pluginError: inout (any Error)?
    ) async throws {
        let groups = try groupByTarget(snap: snap, requests: requests, slots: slots, indices: indices)
        var outcomes = [GroupOutcome]()
        if groups.count == 1, let (node, groupIndices) = groups.first {
            outcomes.append(await runGroup(node, indices: groupIndices, requests: requests))
        } else {
            await withTaskGroup(of: GroupOutcome.self) { group in
                for (node, groupIndices) in groups {
                    group.addTask {
                        await self.runGroup(node, indices: groupIndices, requests: requests)
                    }
                }
                for await outcome in group {
                    outcomes.append(outcome)
                }
            }
        }

        var failed = [Int]()
        var retryable: (any Error)?
        var fatal: (any Error)?
        let now = monotonicMs()
        for outcome in outcomes {
            maybeSent = maybeSent || outcome.maybeSent
            switch outcome.results {
            case .failure(let error):
                let changesPlugins = outcome.indices.contains { TremulaCommands.changesPlugins(requests[$0]) }
                if outcome.maybeSent && changesPlugins {
                    fatal = FinalError(error: error)
                } else if (error as? TremulaError)?.isRetryable == true {
                    retryable = error
                    failed.append(contentsOf: outcome.indices)
                } else {
                    fatal = error
                }
            case .success(let groupResults):
                // Each error is judged by itself. If one is temporary, the whole group is repeated, because that
                // keeps the order.
                var isRepeated = false
                for (index, result) in zip(outcome.indices, groupResults) {
                    switch result {
                    case .success(let value):
                        results[index] = value
                        if TremulaCommands.isWrite(requests[index]), let slot = slots[index] {
                            markWritten(slot: slot, at: now)
                        }
                    case .failure(let error):
                        if TremulaCommands.changesPlugins(requests[index]) {
                            pluginError = pluginError ?? (error as? TremulaError)?.unlessSent(maybeSent) ?? error
                        } else if (error as? TremulaError)?.isRetryable == true {
                            retryable = error
                            isRepeated = true
                        } else {
                            fatal = fatal ?? error
                        }
                    }
                }
                if isRepeated {
                    failed.append(contentsOf: outcome.indices.filter { !TremulaCommands.changesPlugins(requests[$0]) })
                }
            }
        }
        if let fatal {
            throw fatal
        }
        if let retryable {
            indices = failed.sorted()
            throw retryable
        }
    }

    private func groupByTarget(
        snap: TopologySnapshot,
        requests: [TremulaRequest],
        slots: [Int?],
        indices: [Int]
    ) throws -> [ClusterNodeInfo: [Int]] {
        var writtenSlots = Set<Int?>()
        for idx in indices {
            if TremulaCommands.isWrite(requests[idx]) {
                writtenSlots.insert(slots[idx])
            }
        }

        var pinnedTargets = [Int?: ClusterNodeInfo]()
        var groups = [ClusterNodeInfo: [Int]]()
        // The order of these matters, so one node gets all of them.
        let pluginTarget = try indices.first { TremulaCommands.isAboutPlugins(requests[$0]) }.map { idx in
            try selectTarget(snap: snap, request: requests[idx], slot: slots[idx], isWrite: false)
        }
        for idx in indices {
            let slot = slots[idx]
            let node: ClusterNodeInfo
            if let pluginTarget, TremulaCommands.isAboutPlugins(requests[idx]) {
                node = pluginTarget
            } else if writtenSlots.contains(slot) {
                if let pinned = pinnedTargets[slot] {
                    node = pinned
                } else {
                    let chosen = try selectTarget(snap: snap, request: requests[idx], slot: slot, isWrite: true)
                    pinnedTargets[slot] = chosen
                    node = chosen
                }
            } else {
                node = try selectTarget(snap: snap, request: requests[idx], slot: slot, isWrite: false)
            }
            groups[node, default: []].append(idx)
        }
        return groups
    }

    /// `body` says whether something may have arrived, now or in an earlier attempt.
    private func repeatUntilDone(
        maybeSent: inout Bool,
        _ body: (inout Bool) async throws -> Void
    ) async throws {
        let deadlineMs: Int64?
        if let writeTimeout {
            let comps = writeTimeout.components
            let ms = comps.seconds * 1000 + comps.attoseconds / 1_000_000_000_000_000
            deadlineMs = monotonicMs() + ms
        } else {
            deadlineMs = nil
        }

        var attempts = 0
        while true {
            attempts += 1
            do {
                try await body(&maybeSent)
                return
            } catch let err as TremulaError {
                if !err.isRetryable || isClosed {
                    throw err.unlessSent(maybeSent)
                }
                if let deadlineMs, monotonicMs() > deadlineMs {
                    throw err.unlessSent(maybeSent)
                }
            } catch {
                throw error
            }
            try await tryElsewhere(attempts: attempts)
        }
    }

    private func tryElsewhere(attempts: Int) async throws {
        if attempts > 1 {
            let cap = min(250, 5 << min(attempts, 6))
            let delayMs = Int.random(in: 1...cap)
            try await Task.sleep(for: .milliseconds(delayMs))
        }
        await refreshTogether()
        try Task.checkCancellation()
    }

    private func withWriteIds<T>(
        requests: [TremulaRequest],
        slots: [Int?],
        body: ([TremulaRequest]) async throws -> T
    ) async throws -> T {
        var taken = [(WriteIds, WriteId)]()
        var identified = [TremulaRequest]()
        identified.reserveCapacity(requests.count)

        for (i, req) in requests.enumerated() {
            if !TremulaCommands.isWrite(req) || req.opts?["write_id"] != nil {
                identified.append(req)
            } else {
                let ids = writeIds(for: slots[i])
                let id = ids.take()
                taken.append((ids, id))
                identified.append(id.attaching(to: req))
            }
        }

        defer {
            for (ids, id) in taken {
                ids.answered(id)
            }
        }
        return try await body(identified)
    }

    private func writeIds(for slot: Int?) -> WriteIds {
        guard let slot else { return nilWriteIds }
        lock.lock()
        defer { lock.unlock() }
        if slot < slotWriteIds.count, let existing = slotWriteIds[slot] {
            return existing
        }
        if slot >= slotWriteIds.count {
            slotWriteIds.append(contentsOf: repeatElement(nil, count: slot - slotWriteIds.count + 1))
        }
        let created = WriteIds(session: "\(runId).\(slot)")
        slotWriteIds[slot] = created
        return created
    }

    // MARK: - Routing & Topology

    private func slotOf(_ request: TremulaRequest, router: ShardRouter) -> Int? {
        if let path = request.path, request.op != "batch" {
            return router.slot(for: path)
        }
        for path in TremulaCommands.extractPaths(request) {
            return router.slot(for: path)
        }
        return nil
    }

    private func selectTarget(
        snap: TopologySnapshot,
        request: TremulaRequest,
        slot: Int?,
        isWrite: Bool
    ) throws -> ClusterNodeInfo {
        guard !snap.nodeList.isEmpty else {
            throw TremulaError.io("No cluster nodes available")
        }
        let now = monotonicMs()
        var primaryOnly = isWrite || request.opts?["consistency"]?.stringValue == "primary"

        if let slot, slot >= 0, slot < snap.slots.count {
            let placement = snap.slots[slot]
            if now - lastWritten(slot: slot) < TremulaClusterClient.readYourWritesMs {
                primaryOnly = true
            }
            let targetId: String? = primaryOnly
                ? placement.primary
                : placement.copies.randomElement()
            if let targetId, let node = snap.nodes[targetId], !shouldAvoid(node.id, now: now) {
                return node
            }
        }

        let good = snap.nodeList.filter { !shouldAvoid($0.id, now: now) }
        return (good.randomElement() ?? snap.nodeList.randomElement())!
    }

    private func applyTopology(_ topology: [String: TremulaValue]) throws {
        guard let epoch = topology["epoch"]?.intValue,
              let slotCount = topology["slot_count"]?.intValue,
              let defaultDepth = topology["default_depth"]?.intValue,
              let rulesMap = topology["rules"]?.mapValue,
              let nodesMap = topology["nodes"]?.mapValue,
              let slotsArr = topology["slots"]?.arrayValue
        else {
            throw TremulaError.protocolError("Malformed cluster.topology payload")
        }

        var rules = [String: Int]()
        for (prefix, depthVal) in rulesMap {
            if let d = depthVal.intValue {
                rules[prefix] = Int(d)
            }
        }
        let router = ShardRouter(slotCount: Int(slotCount), defaultDepth: Int(defaultDepth), rules: rules)

        var activeNodes = [String: ClusterNodeInfo]()
        for (id, val) in nodesMap {
            let info = try ClusterNodeInfo.fromValue(id: id, value: val)
            if !info.suspended {
                activeNodes[id] = info
            }
        }

        var placements = [SlotPlacement]()
        placements.reserveCapacity(slotsArr.count)
        for raw in slotsArr {
            guard let slotMap = raw.mapValue else { continue }
            let primary = slotMap["primary"]?.stringValue
            var copies = [String]()
            if let inSync = slotMap["in_sync"]?.arrayValue {
                for item in inSync {
                    if let id = item.stringValue, activeNodes[id] != nil {
                        copies.append(id)
                    }
                }
            }
            if let primary, activeNodes[primary] != nil, !copies.contains(primary) {
                copies.append(primary)
            }
            placements.append(SlotPlacement(primary: primary, copies: copies))
        }

        var keepIds: Set<String>?
        lock.lock()
        if epoch >= snapshot.epoch && !activeNodes.isEmpty {
            if lastWrittenMs.count != placements.count {
                lastWrittenMs = Array(repeating: Int64.min / 2, count: placements.count)
            }
            failedAtMs = failedAtMs.filter { activeNodes[$0.key] != nil }
            snapshot = TopologySnapshot(
                epoch: epoch,
                router: router,
                nodes: activeNodes,
                nodeList: Array(activeNodes.values),
                slots: placements
            )
            keepIds = Set(activeNodes.keys)
        }
        lock.unlock()

        if let keepIds {
            peerPool.keepOnly(keepIds)
        }
    }

    // MARK: - In-Flight Tracking & Background Watcher

    /// Sets `maybeSent` unless it is certain that nothing has arrived.
    private func sendTo<T>(
        _ node: ClusterNodeInfo,
        maybeSent: inout Bool,
        _ body: (TremulaClient) async throws -> T
    ) async throws -> T {
        let token = beginInFlight()
        defer { endInFlight(token) }

        do {
            let client = try await peerPool.get(node)
            do {
                let result = try await body(client)
                maybeSent = true
                return result
            } catch TremulaError.notSent(let reason) {
                throw TremulaError.notSent(reason)
            } catch {
                maybeSent = true
                throw error
            }
        } catch let err as TremulaError {
            if case .io = err {
                recordFailure(node.id)
            } else if case .timeout = err {
                recordFailure(node.id)
            } else if case .notSent = err {
                recordFailure(node.id)
            }
            throw err
        }
    }

    private func beginInFlight() -> UInt64 {
        let now = monotonicMs()
        lock.lock()
        nextInFlightToken &+= 1
        let token = nextInFlightToken
        inFlightSinceMs[token] = now
        let shouldStartWatcher = (watcherTask == nil && !_isClosed)
        if shouldStartWatcher {
            watcherTask = Task { [weak self] in
                await self?.watchOutstanding()
            }
        }
        lock.unlock()
        return token
    }

    private func endInFlight(_ token: UInt64) {
        lock.lock()
        inFlightSinceMs.removeValue(forKey: token)
        lock.unlock()
    }

    private func watchOutstanding() async {
        var idleTicks = 0
        var backoffMs = TremulaClusterClient.watchMs
        var lastRefreshMs: Int64 = 0

        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(TremulaClusterClient.watchMs))

            enum WatchAction {
                case stop
                case idle
                case check(now: Int64, isLate: Bool)
            }

            let action: WatchAction = lock.withLock {
                if _isClosed {
                    watcherTask = nil
                    return .stop
                }
                if inFlightSinceMs.isEmpty {
                    idleTicks += 1
                    if idleTicks > 50 {
                        watcherTask = nil
                        return .stop
                    }
                    return .idle
                }
                idleTicks = 0
                let now = monotonicMs()
                let isLate = inFlightSinceMs.values.contains { now - $0 > TremulaClusterClient.patienceMs }
                return .check(now: now, isLate: isLate)
            }

            switch action {
            case .stop:
                return
            case .idle:
                backoffMs = TremulaClusterClient.watchMs
            case .check(let now, let isLate):
                if isLate {
                    if now - lastRefreshMs >= backoffMs {
                        lastRefreshMs = now
                        await refreshTogether()
                        backoffMs = min(backoffMs * 2, TremulaClusterClient.maxRefreshBackoffMs)
                    }
                } else {
                    backoffMs = TremulaClusterClient.watchMs
                }
            }
        }
    }

    private func refreshTogether() async {
        let task: Task<Void, Never> = lock.withLock {
            if let existing = activeRefreshTask {
                return existing
            }
            let created = Task { [weak self] in
                guard let self else { return }
                _ = try? await self.refresh()
                self.lock.withLock {
                    self.activeRefreshTask = nil
                }
            }
            activeRefreshTask = created
            return created
        }
        await task.value
    }

    private func currentSnapshot() -> TopologySnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    private func markWritten(slot: Int, at now: Int64) {
        lock.lock()
        if slot >= 0 && slot < lastWrittenMs.count {
            lastWrittenMs[slot] = now
        }
        lock.unlock()
    }

    private func lastWritten(slot: Int) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard slot >= 0 && slot < lastWrittenMs.count else { return Int64.min / 2 }
        return lastWrittenMs[slot]
    }

    private func recordFailure(_ nodeId: String) {
        let now = monotonicMs()
        lock.lock()
        failedAtMs[nodeId] = now
        lock.unlock()
    }

    private func shouldAvoid(_ nodeId: String, now: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let failedAt = failedAtMs[nodeId] else { return false }
        return now - failedAt < TremulaClusterClient.avoidMs
    }

    private func monotonicMs() -> Int64 {
        Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }
}

// MARK: - Peer Connection Pool

private final class PeerPool: @unchecked Sendable {
    private static let connectTimeout: Duration = .seconds(2)

    private final class PeerEntry {
        var client: TremulaClient?
        var connectTask: Task<TremulaClient, Error>?
    }

    private let token: String?
    private let tls: TLSConfiguration
    private let lock = NSLock()
    private var peers: [String: PeerEntry] = [:]
    private var isClosed = false

    init(token: String?, tls: TLSConfiguration) {
        self.token = token
        self.tls = tls
    }

    func get(_ node: ClusterNodeInfo) async throws -> TremulaClient {
        enum Lookup {
            case ready(TremulaClient)
            case wait(PeerEntry, Task<TremulaClient, Error>)
        }

        let lookup: Lookup = try lock.withLock {
            if isClosed {
                throw TremulaError.notSent("Cluster client is closed")
            }
            let entry = peers[node.id] ?? {
                let e = PeerEntry()
                peers[node.id] = e
                return e
            }()
            if let existing = entry.client, !existing.isClosed {
                return .ready(existing)
            }
            if let inFlight = entry.connectTask {
                return .wait(entry, inFlight)
            }
            let token = self.token
            var nodeTLS = self.tls
            if nodeTLS.enabled && nodeTLS.serverName == nil {
                nodeTLS.serverName = node.tlsName ?? node.host
            }
            let created = Task<TremulaClient, Error> {
                try await TremulaClient.connect(
                    host: node.host,
                    port: node.port,
                    token: token,
                    tls: nodeTLS,
                    connectTimeout: PeerPool.connectTimeout
                )
            }
            entry.connectTask = created
            return .wait(entry, created)
        }

        let entry: PeerEntry
        let task: Task<TremulaClient, Error>
        switch lookup {
        case .ready(let client):
            return client
        case .wait(let e, let t):
            entry = e
            task = t
        }

        do {
            let client = try await task.value
            let keep: Bool = lock.withLock {
                guard peers[node.id] === entry else { return false }
                if entry.connectTask == task {
                    entry.client = client
                    entry.connectTask = nil
                }
                // Somebody else who waited for this connection may have been faster.
                return entry.client === client
            }
            if !keep {
                await client.close()
                throw TremulaError.io("Node \(node.id) was dropped while connecting")
            }
            return client
        } catch {
            lock.withLock {
                if peers[node.id] === entry && entry.connectTask == task {
                    entry.connectTask = nil
                }
            }
            throw error
        }
    }

    func drop(_ id: String) {
        lock.lock()
        guard let entry = peers.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        let client = entry.client
        let connectTask = entry.connectTask
        entry.client = nil
        entry.connectTask = nil
        lock.unlock()

        connectTask?.cancel()
        client?.closeSync()
    }

    func keepOnly(_ activeIds: Set<String>) {
        lock.lock()
        let gone = peers.keys.filter { !activeIds.contains($0) }
        lock.unlock()
        for id in gone {
            drop(id)
        }
    }

    func closeAll() {
        lock.lock()
        isClosed = true
        let allIds = Array(peers.keys)
        lock.unlock()
        for id in allIds {
            drop(id)
        }
    }
}
