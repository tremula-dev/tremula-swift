import Foundation
import XCTest
@testable import Tremula

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

final class IntegrationTests: XCTestCase {
    private static let defaultBinaryPath = "/Users/stephenbelanger/Code/crystal/tremula/tremula/bin/tremula"

    private func tremulaBinaryURL() throws -> URL {
        let path = ProcessInfo.processInfo.environment["TREMULA_BIN"] ?? Self.defaultBinaryPath
        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw XCTSkip("Tremula server binary not found at \(path); skipping live integration tests.")
        }
        return URL(fileURLWithPath: path)
    }

    private func allocateEphemeralPort() throws -> Int {
        #if os(Linux)
        let sockStream = Int32(SOCK_STREAM.rawValue)
        #else
        let sockStream = SOCK_STREAM
        #endif

        let fd = socket(AF_INET, sockStream, 0)
        guard fd >= 0 else {
            throw TremulaError.io("Failed to allocate ephemeral port socket")
        }
        defer {
            #if canImport(Darwin)
            _ = Darwin.close(fd)
            #elseif canImport(Glibc)
            _ = Glibc.close(fd)
            #endif
        }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr -> Int32 in
                #if canImport(Darwin)
                return Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                #elseif canImport(Glibc)
                return Glibc.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        guard bound == 0 else {
            throw TremulaError.io("Failed to bind ephemeral port")
        }

        var outAddr = sockaddr_in()
        var outLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &outAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &outLen)
            }
        }
        guard got == 0 else {
            throw TremulaError.io("Failed to query bound port")
        }
        return Int(UInt16(bigEndian: outAddr.sin_port))
    }

    private final class ServerInstance {
        let process: Process
        let port: Int
        let stderrPipe: Pipe

        init(binary: URL, port: Int, arguments: [String]) throws {
            self.port = port
            self.process = Process()
            self.stderrPipe = Pipe()
            process.executableURL = binary
            process.arguments = arguments
            process.standardOutput = Pipe()
            process.standardError = stderrPipe
            try process.run()
        }

        func waitUntilReady(timeout: Duration = .seconds(10)) async throws {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if !process.isRunning {
                    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    let errText = String(data: errData, encoding: .utf8) ?? ""
                    throw TremulaError.io("Server on port \(port) exited early (status \(process.terminationStatus)): \(errText)")
                }
                do {
                    let probe = try await TremulaClient.connect(host: "127.0.0.1", port: port, connectTimeout: .milliseconds(250))
                    _ = try await probe.ping()
                    await probe.close()
                    return
                } catch {
                    try? await Task.sleep(for: .milliseconds(30))
                }
            }
            throw TremulaError.timeout
        }

        func stop(force: Bool = false) {
            guard process.isRunning else { return }
            if force {
                kill(process.processIdentifier, SIGKILL)
            } else {
                process.terminate()
            }
            let deadline = Date().addingTimeInterval(3.0)
            while process.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }

        deinit {
            stop(force: true)
        }
    }

    // MARK: - Standalone Full Feature Suite

    func testStandaloneFullFeatureSuite() async throws {
        let binary = try tremulaBinaryURL()
        let port = try allocateEphemeralPort()
        let server = try ServerInstance(
            binary: binary,
            port: port,
            arguments: ["--host=127.0.0.1", "--port=\(port)", "--allow-unauthenticated"]
        )
        defer { server.stop() }
        try await server.waitUntilReady()

        let client = try await TremulaClient.connect(host: "127.0.0.1", port: port)
        defer { client.closeSync() }

        // 1. Ping & Hello & Admin
        let pong = try await client.ping()
        XCTAssertEqual(pong, "pong")
        let echo = try await client.ping("hello-swift")
        XCTAssertEqual(echo, "hello-swift")

        let hello = try await client.hello()
        XCTAssertEqual(hello["server"], "tremula")
        XCTAssertEqual(hello["wire_version"], 1)
        XCTAssertEqual(hello["encoding"], "cbor")

        let info = try await client.info()
        XCTAssertFalse(info.isEmpty)
        let metrics = try await client.metrics()
        XCTAssertFalse(metrics.isEmpty)

        // 2. Tree operations, conditional set, filter queries, merge, children
        let setOk = try await client.set("users.u1", value: [
            "name": "Alice",
            "active": true,
            "score": 10,
            "cart": [
                ["sku": "A1", "qty": 2],
                ["sku": "B2", "qty": 1],
                ["sku": "C3", "qty": 5],
            ],
        ])
        XCTAssertTrue(setOk)
        let name1 = try await client.get("users.u1.name")
        XCTAssertEqual(name1, "Alice")
        let nameExists = try await client.exists("users.u1.name")
        XCTAssertTrue(nameExists)
        let nameType = try await client.type("users.u1.name")
        XCTAssertEqual(nameType, "string")
        let missingType = try await client.type("users.missing")
        XCTAssertEqual(missingType, "none")

        // Filter query: cart[?(@.qty > 1)].sku
        let filteredSkus = try await client.get("users.u1.cart[?(@.qty > 1)].sku")
        XCTAssertEqual(filteredSkus, .array(["A1", "C3"]))

        // getMeta & ifVersion / nx / xx
        let meta = try await client.getMeta("users.u1.name")
        XCTAssertEqual(meta?["value"], "Alice")
        let ver = try XCTUnwrap(meta?["version"]?.intValue)
        let nxRes = try await client.set("users.u1.name", value: "Bob", nx: true)
        XCTAssertFalse(nxRes)
        let casOk = try await client.set("users.u1.name", value: "Alicia", ifVersion: ver)
        XCTAssertTrue(casOk)
        let casStale = try await client.set("users.u1.name", value: "Stale", ifVersion: ver)
        XCTAssertFalse(casStale)
        let updatedName = try await client.get("users.u1.name")
        XCTAssertEqual(updatedName, "Alicia")

        // merge & children
        let merged = try await client.merge("users.u1", value: ["role": "admin"])
        XCTAssertTrue(merged)
        let role = try await client.get("users.u1.role")
        XCTAssertEqual(role, "admin")
        let childKeys = try await client.children("users.u1")
        XCTAssertTrue(childKeys.contains("name"))
        XCTAssertTrue(childKeys.contains("role"))

        // Counters & toggle
        let h1 = try await client.incr("counters.hits")
        XCTAssertEqual(h1, 1)
        let h2 = try await client.incr("counters.hits", delta: 9)
        XCTAssertEqual(h2, 10)
        let h3 = try await client.decr("counters.hits", delta: 3)
        XCTAssertEqual(h3, 7)
        let f1 = try await client.incrFloat("counters.ratio", delta: 1.5)
        XCTAssertEqual(f1, 1.5, accuracy: 0.0001)
        let f2 = try await client.incrFloat("counters.ratio", delta: 0.25)
        XCTAssertEqual(f2, 1.75, accuracy: 0.0001)
        let t1 = try await client.toggle("flags.dark")
        XCTAssertTrue(t1)
        let t2 = try await client.toggle("flags.dark")
        XCTAssertFalse(t2)

        // TTL: expire, pttl, ttl, touch, persist
        _ = try await client.set("ephemeral.k", value: "v")
        let pttlNone = try await client.pttl("ephemeral.k")
        XCTAssertEqual(pttlNone, -1)
        let expired = try await client.expire("ephemeral.k", ttlMs: 30_000)
        XCTAssertTrue(expired)
        let remainingMs = try await client.pttl("ephemeral.k")
        XCTAssertGreaterThan(remainingMs, 0)
        let remainingS = try await client.ttl("ephemeral.k")
        XCTAssertGreaterThan(remainingS, 0)
        let touched = try await client.touch("ephemeral.k")
        XCTAssertTrue(touched)
        let persisted = try await client.persist("ephemeral.k")
        XCTAssertTrue(persisted)
        let pttlAfter = try await client.pttl("ephemeral.k")
        XCTAssertEqual(pttlAfter, -1)

        // del & dbsize & memory
        let deleted = try await client.del("ephemeral.k")
        XCTAssertEqual(deleted, 1)
        let existsAfterDel = try await client.exists("ephemeral.k")
        XCTAssertFalse(existsAfterDel)
        let dbSize = try await client.dbsize()
        XCTAssertGreaterThanOrEqual(dbSize, 1)
        let memUsage = try await client.memoryUsage("users.u1")
        XCTAssertNotNil(memUsage)
        let memStats = try await client.memoryStats()
        XCTAssertFalse(memStats.isEmpty)
        let memTop = try await client.memoryTop(limit: 5)
        XCTAssertFalse(memTop.isEmpty)

        // Sharding admin
        let depthSet = try await client.shardSetDepth("tenants", depth: 2)
        XCTAssertTrue(depthSet)
        let rules = try await client.shardRules()
        XCTAssertEqual(rules["tenants"], 2)
        let route = try await client.shardRoute("tenants.t1.data")
        XCTAssertEqual(route["single_shard"], true)
        XCTAssertEqual(route["owner_key"], "tenants.t1")
        let depthDeleted = try await client.shardDelDepth("tenants")
        XCTAssertTrue(depthDeleted)
        let sStats = try await client.shardStats()
        XCTAssertFalse(sStats.isEmpty)

        // 3. Atomic Batches (passing & failing guards)
        _ = try await client.set("acct.balance", value: 100)
        let committed = try await client.batch(
            [
                TremulaRequest("decr", path: "acct.balance", value: 30),
                TremulaRequest("set", path: "acct.last_op", value: "withdraw"),
            ],
            guards: [["path": "acct.balance", "op": ">=", "value": 30]]
        )
        XCTAssertEqual(committed["committed"], true)
        let bal1 = try await client.get("acct.balance")
        XCTAssertEqual(bal1, 70)

        let aborted = try await client.batch(
            [TremulaRequest("decr", path: "acct.balance", value: 500)],
            guards: [["path": "acct.balance", "op": ">=", "value": 500]]
        )
        XCTAssertEqual(aborted["committed"], false)
        XCTAssertEqual(aborted["failed_guard"], 0)
        let bal2 = try await client.get("acct.balance")
        XCTAssertEqual(bal2, 70)

        // 4. Leases
        let lease1 = try await client.leaseAcquire("locks.job1", ttlMs: 10_000, owner: "worker-a")
        XCTAssertEqual(lease1["acquired"], true)
        let fence1 = try XCTUnwrap(lease1["fence"]?.intValue)
        let lease2 = try await client.leaseAcquire("locks.job1", ttlMs: 10_000, owner: "worker-b")
        XCTAssertEqual(lease2["acquired"], false)
        let renewed = try await client.leaseRenew("locks.job1", fence: fence1, ttlMs: 15_000)
        XCTAssertEqual(renewed["renewed"], true)
        let fence2 = try XCTUnwrap(renewed["fence"]?.intValue)
        let released = try await client.leaseRelease("locks.job1", fence: fence2)
        XCTAssertTrue(released)

        // 5. Lists
        let lp1 = try await client.listPush("lists.q", values: ["a", "b"])
        XCTAssertEqual(lp1, 2)
        let lp2 = try await client.listPush("lists.q", values: ["z"], left: true)
        XCTAssertEqual(lp2, 3)
        let llen = try await client.listLen("lists.q")
        XCTAssertEqual(llen, 3)
        let lrange = try await client.listRange("lists.q", start: 0, stop: -1)
        XCTAssertEqual(lrange, ["z", "a", "b"])
        let lpopLeft = try await client.listPop("lists.q", left: true)
        XCTAssertEqual(lpopLeft, "z")
        let lpopRight = try await client.listPop("lists.q")
        XCTAssertEqual(lpopRight, "b")

        // 6. Sets (CBOR Tag 258)
        let sadd = try await client.setAdd("sets.tags", members: ["swift", "cbor", "swift"])
        XCTAssertEqual(sadd, 2)
        let scard = try await client.setCard("sets.tags")
        XCTAssertEqual(scard, 2)
        let isSwift = try await client.setIsMember("sets.tags", member: "swift")
        XCTAssertTrue(isSwift)
        let isGo = try await client.setIsMember("sets.tags", member: "go")
        XCTAssertFalse(isGo)
        let members = try await client.setMembers("sets.tags")
        XCTAssertEqual(Set(members), Set([.string("swift"), .string("cbor")]))
        let srem = try await client.setRem("sets.tags", members: ["cbor"])
        XCTAssertEqual(srem, 1)

        // 7. Sorted Sets
        let zadd = try await client.zsetAdd("zsets.lb", entries: [("alice", 10.0), ("bob", 25.0), ("carol", 15.0)])
        XCTAssertEqual(zadd, 3)
        let zcard = try await client.zsetCard("zsets.lb")
        XCTAssertEqual(zcard, 3)
        let bobScore = try await client.zsetScore("zsets.lb", member: "bob")
        XCTAssertEqual(bobScore, 25.0)
        let bobRank = try await client.zsetRank("zsets.lb", member: "bob", reverse: true)
        XCTAssertEqual(bobRank, 0)
        let top2 = try await client.zsetRange("zsets.lb", start: 0, stop: 1, reverse: true)
        XCTAssertEqual(top2.count, 2)
        XCTAssertEqual(top2[0]["member"], "bob")
        let byScore = try await client.zsetRangeByScore("zsets.lb", min: 10.0, max: 20.0)
        XCTAssertEqual(byScore.count, 2)
        let aliceNewScore = try await client.zsetIncr("zsets.lb", member: "alice", delta: 30.0)
        XCTAssertEqual(aliceNewScore, 40.0)
        let poppedMin = try await client.zsetPopMin("zsets.lb", count: 1)
        XCTAssertEqual(poppedMin.first?["member"], "carol")
        let poppedMax = try await client.zsetPopMax("zsets.lb", count: 1)
        XCTAssertEqual(poppedMax.first?["member"], "alice")
        let zrem = try await client.zsetRem("zsets.lb", members: ["bob"])
        XCTAssertEqual(zrem, 1)

        // 8. Streams + Consumer Groups
        let sid1 = try await client.streamAdd("streams.events", payload: ["type": "signup", "user": "u1"])
        let sid2 = try await client.streamAdd("streams.events", payload: ["type": "click", "user": "u1"])
        let slen = try await client.streamLen("streams.events")
        XCTAssertEqual(slen, 2)
        let srange = try await client.streamRange("streams.events")
        XCTAssertEqual(srange.count, 2)
        XCTAssertEqual(srange[0]["id"], .string(sid1))

        let groupCreated = try await client.streamGroupCreate("streams.events", group: "workers", start: "0-0")
        XCTAssertTrue(groupCreated)
        let delivered = try await client.streamGroupRead("streams.events", group: "workers", consumer: "c1", count: 10)
        XCTAssertEqual(delivered.count, 2)
        let pending = try await client.streamGroupPending("streams.events", group: "workers")
        XCTAssertEqual(pending.count, 2)
        let acked = try await client.streamGroupAck("streams.events", group: "workers", ids: [sid1, sid2])
        XCTAssertEqual(acked, 2)
        let pendingAfter = try await client.streamGroupPending("streams.events", group: "workers")
        XCTAssertEqual(pendingAfter.count, 0)
        let trimmed = try await client.streamTrim("streams.events", maxLen: 1)
        XCTAssertEqual(trimmed, 1)
        let slenAfter = try await client.streamLen("streams.events")
        XCTAssertEqual(slenAfter, 1)

        // 9. Bloom Filters
        let bAdded = try await client.bloomAdd("bloom.seen", items: ["k1", "k2"], capacity: 1000, errorRate: 0.01)
        XCTAssertEqual(bAdded, 2)
        let bHasK1 = try await client.bloomExists("bloom.seen", item: "k1")
        XCTAssertTrue(bHasK1)
        let bHasMissing = try await client.bloomExists("bloom.seen", item: "never-added-xyz")
        XCTAssertFalse(bHasMissing)
        let bInfo = try await client.bloomInfo("bloom.seen")
        XCTAssertEqual(bInfo?["count"], 2)

        // 10. HyperLogLog
        let hllA = try await client.hllAdd("hll.a", items: ["u1", "u2", "u3"])
        XCTAssertTrue(hllA)
        let hllB = try await client.hllAdd("hll.b", items: ["u3", "u4", "u5"])
        XCTAssertTrue(hllB)
        let hllACount = try await client.hllCount("hll.a")
        XCTAssertGreaterThanOrEqual(hllACount, 2)
        let mergedCount = try await client.hllMerge("hll.merged", sources: ["hll.a", "hll.b"])
        XCTAssertGreaterThanOrEqual(mergedCount, 4)

        // 11. Time Series + Aggregation
        _ = try await client.tsAdd("ts.cpu", value: 10.0, timestampMs: 1_000)
        _ = try await client.tsAdd("ts.cpu", value: 20.0, timestampMs: 1_500)
        _ = try await client.tsAdd("ts.cpu", value: 40.0, timestampMs: 2_200)
        let tsLength = try await client.tsLen("ts.cpu")
        XCTAssertEqual(tsLength, 3)
        let tsRange = try await client.tsRange("ts.cpu", fromMs: 1_000, toMs: 2_500)
        XCTAssertEqual(tsRange.count, 3)
        let latest = try await client.tsLatest("ts.cpu")
        XCTAssertEqual(latest?.first, 2_200)
        let agg = try await client.tsAggregate("ts.cpu", agg: "avg", bucketMs: 1_000)
        XCTAssertEqual(agg.count, 2)
        XCTAssertEqual(agg[0][1]?.doubleValue ?? 0, 15.0, accuracy: 0.001)
        XCTAssertEqual(agg[1][1]?.doubleValue ?? 0, 40.0, accuracy: 0.001)

        // 12. Bitmaps
        let prevBit1 = try await client.bitSet("bits.a", offset: 1, value: 1)
        XCTAssertEqual(prevBit1, 0)
        let prevBit5 = try await client.bitSet("bits.a", offset: 5, value: 1)
        XCTAssertEqual(prevBit5, 0)
        let gotBit5 = try await client.bitGet("bits.a", offset: 5)
        XCTAssertEqual(gotBit5, 1)
        let bCountA = try await client.bitCount("bits.a")
        XCTAssertEqual(bCountA, 2)
        _ = try await client.bitSet("bits.b", offset: 5, value: 1)
        let opBytes = try await client.bitOp("bits.and", op: "and", sources: ["bits.a", "bits.b"])
        XCTAssertGreaterThanOrEqual(opBytes, 1)
        let bCountAnd = try await client.bitCount("bits.and")
        XCTAssertEqual(bCountAnd, 1)

        // 13. Secondary Indexes
        _ = try await client.set("docs.d1", value: ["status": "open", "title": "One"])
        _ = try await client.set("docs.d2", value: ["status": "closed", "title": "Two"])
        _ = try await client.set("docs.d3", value: ["status": "open", "title": "Three"])
        _ = try await client.indexCreate(name: "docs_status", prefix: "docs", field: "status")
        let indexes = try await client.indexList()
        XCTAssertFalse(indexes.isEmpty)
        let openPaths = try await client.indexQuery(name: "docs_status", value: "open")
        XCTAssertEqual(Set(openPaths.arrayValue ?? []), Set([.string("docs.d1"), .string("docs.d3")]))
        let openWithVals = try await client.indexQuery(name: "docs_status", value: "open", includeValues: true)
        XCTAssertEqual(openWithVals["docs.d1"]?["title"], "One")
        let dropped = try await client.indexDrop(name: "docs_status")
        XCTAssertTrue(dropped)

        // 14. Prepared Path ("PH" 6-byte handle)
        let handle = try await client.preparePath("prepared.counter")
        XCTAssertEqual(handle.count, 6)
        XCTAssertEqual(handle.prefix(2), Data([0x50, 0x48])) // "PH"
        let pSet = try await client.set(planBytes: handle, value: 41)
        XCTAssertTrue(pSet)
        let pIncr = try await client.incr(planBytes: handle)
        XCTAssertEqual(pIncr, 42)
        let pExists = try await client.exists(planBytes: handle)
        XCTAssertTrue(pExists)
        let pVal = try await client.get(planBytes: handle)
        XCTAssertEqual(pVal, 42)
        let pDel = try await client.del(planBytes: handle)
        XCTAssertEqual(pDel, 1)

        // 15. Pipeline
        let pipeResults = try await client.pipeline([
            TremulaRequest("set", path: "pipe.a", value: 10),
            TremulaRequest("incr", path: "pipe.a", value: 5),
            TremulaRequest("get", path: "pipe.a"),
            TremulaRequest("ping", value: "ok"),
        ])
        XCTAssertEqual(pipeResults, [.bool(true), .int(15), .int(15), .string("ok")])

        // 16. sendNoReply (NO_REPLY, id 0)
        try await client.sendNoReply("incr", path: "noreply.count")
        try await client.sendNoReply("incr", path: "noreply.count")
        let noReplyCount = try await client.get("noreply.count")
        XCTAssertEqual(noReplyCount, 2)

        // 17. Live Push Subscriptions (watch, streamFollow, liveQuery, unsubscribe)
        let watchSub = try await client.watch("live.watched")
        XCTAssertEqual(watchSub.ack["path"], "live.watched")
        _ = try await client.set("live.watched.k", value: "v1")
        let watchEvent = await watchSub.next(timeout: .seconds(3))
        XCTAssertEqual(watchEvent?["kind"], "watch")
        XCTAssertEqual(watchEvent?["event"], "change")
        XCTAssertEqual(watchEvent?["path"], "live.watched.k")
        XCTAssertEqual(watchEvent?["value"], "v1")
        let watchUnsub = try await client.unsubscribe(watchSub)
        XCTAssertTrue(watchUnsub)
        XCTAssertTrue(watchSub.isClosed)

        let streamSub = try await client.streamFollow("live.stream", after: "$")
        let followedId = try await client.streamAdd("live.stream", payload: ["msg": "hello"])
        let streamEvent = await streamSub.next(timeout: .seconds(3))
        XCTAssertEqual(streamEvent?["kind"], "stream")
        XCTAssertEqual(streamEvent?["event"], "entry")
        XCTAssertEqual(streamEvent?["id"], .string(followedId))
        XCTAssertEqual(streamEvent?["payload"]?["msg"], "hello")
        let streamUnsub = try await client.unsubscribe(streamSub)
        XCTAssertTrue(streamUnsub)

        _ = try await client.set("live.items", value: [
            ["sku": "X1", "qty": 1],
        ])
        let lqSub = try await client.liveQuery("live.items[?(@.qty > 1)].sku")
        let initialLQ = await lqSub.next(timeout: .seconds(3))
        XCTAssertEqual(initialLQ?["kind"], "live_query")
        XCTAssertEqual(initialLQ?["event"], "initial")
        XCTAssertEqual(initialLQ?["value"], .array([]))

        _ = try await client.set("live.items", value: [
            ["sku": "X1", "qty": 1],
            ["sku": "X2", "qty": 4],
        ])
        let updateLQ = await lqSub.next(timeout: .seconds(3))
        XCTAssertEqual(updateLQ?["event"], "update")
        XCTAssertEqual(updateLQ?["value"], .array(["X2"]))
        let lqUnsub = try await client.unsubscribe(lqSub)
        XCTAssertTrue(lqUnsub)

        // 19. Codable Object Mapping (set encodable, surgical incr/merge, typed get)
        struct CartItem: Codable, Equatable {
            let sku: String
            let qty: Int
        }
        struct Session: Codable, Equatable {
            let user: String
            let views: Int
            let createdAt: Date
            let token: Data
            let tags: Set<String>
            let cart: [CartItem]

            enum CodingKeys: String, CodingKey {
                case user
                case views
                case createdAt = "created_at"
                case token
                case tags
                case cart
            }
        }
        struct SessionPatch: Codable {
            let user: String
        }

        let created = try XCTUnwrap(CBOR.parseRFC3339("2026-04-10T10:00:00Z"))
        let initialSession = Session(
            user: "alice",
            views: 0,
            createdAt: created,
            token: Data([0xde, 0xad, 0xbe, 0xef]),
            tags: ["vip", "swift"],
            cart: [CartItem(sku: "SKU-1", qty: 2), CartItem(sku: "SKU-2", qty: 1)]
        )
        let savedSession = try await client.set("sessions.s1", encodable: initialSession)
        XCTAssertTrue(savedSession)

        // Surgical update on nested counter field
        let viewsAfterIncr = try await client.incr("sessions.s1.views")
        XCTAssertEqual(viewsAfterIncr, 1)

        // Decode full struct back and verify surgical mutation & native types
        let decodedSession = try await client.get("sessions.s1", as: Session.self)
        XCTAssertEqual(decodedSession?.user, "alice")
        XCTAssertEqual(decodedSession?.views, 1)
        XCTAssertEqual(decodedSession?.createdAt, created)
        XCTAssertEqual(decodedSession?.token, Data([0xde, 0xad, 0xbe, 0xef]))
        XCTAssertEqual(decodedSession?.tags, ["vip", "swift"])
        XCTAssertEqual(decodedSession?.cart, [CartItem(sku: "SKU-1", qty: 2), CartItem(sku: "SKU-2", qty: 1)])

        // Typed merge + missing path returns nil
        let mergedSession = try await client.merge("sessions.s1", encodable: SessionPatch(user: "alice-updated"))
        XCTAssertTrue(mergedSession)
        let afterMerge = try await client.get("sessions.s1", as: Session.self)
        XCTAssertEqual(afterMerge?.user, "alice-updated")
        XCTAssertEqual(afterMerge?.views, 1)
        let missingSession = try await client.get("sessions.does_not_exist", as: Session.self)
        XCTAssertNil(missingSession)

        // 18. Error Handling: WRONGTYPE and INVALIDPATH
        _ = try await client.set("errs.str", value: "not-a-list")
        do {
            _ = try await client.listPush("errs.str", values: ["x"])
            XCTFail("Expected wrongType error")
        } catch let err as TremulaError {
            if case .wrongType = err {
                XCTAssertEqual(err.code, "WRONGTYPE")
            } else {
                XCTFail("Expected .wrongType, got \(err)")
            }
        }

        do {
            _ = try await client.get("invalid..[path")
            XCTFail("Expected invalidPath error")
        } catch let err as TremulaError {
            if case .invalidPath = err {
                XCTAssertEqual(err.code, "INVALIDPATH")
            } else {
                XCTFail("Expected .invalidPath, got \(err)")
            }
        }
    }

    // MARK: - ACL Authentication Test

    func testStandaloneAuthentication() async throws {
        let binary = try tremulaBinaryURL()
        let port = try allocateEphemeralPort()
        let server = try ServerInstance(
            binary: binary,
            port: port,
            arguments: ["--host=127.0.0.1", "--port=\(port)", "--acl=secret:admin:*=rwsa"]
        )
        defer { server.stop() }
        try await server.waitUntilReady()

        // Unauthenticated command fails with NOAUTH
        let unauth = try await TremulaClient.connect(host: "127.0.0.1", port: port)
        defer { unauth.closeSync() }
        do {
            _ = try await unauth.get("foo")
            XCTFail("Expected NOAUTH")
        } catch let err as TremulaError {
            XCTAssertEqual(err.code, "NOAUTH")
        }

        // Wrong token fails with NOAUTH
        do {
            _ = try await unauth.auth("wrong-token")
            XCTFail("Expected NOAUTH on wrong token")
        } catch let err as TremulaError {
            XCTAssertEqual(err.code, "NOAUTH")
        }

        // Auto-auth via connect(token:) succeeds
        let authed = try await TremulaClient.connect(host: "127.0.0.1", port: port, token: "secret")
        defer { authed.closeSync() }
        let setRes = try await authed.set("auth.ok", value: true)
        XCTAssertTrue(setRes)
        let getRes = try await authed.get("auth.ok")
        XCTAssertEqual(getRes, true)
    }

    // MARK: - 3-Node File-Backed Cluster Integration & Failover Test

    func testThreeNodeClusterRoutingPipelineAndFailover() async throws {
        let binary = try tremulaBinaryURL()
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tremula-swift-cluster-\(UUID().uuidString)")
        let storeDir = tmpDir.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let ports = [
            try allocateEphemeralPort(),
            try allocateEphemeralPort(),
            try allocateEphemeralPort(),
        ]

        var servers = [ServerInstance]()
        defer {
            for s in servers {
                s.stop()
            }
        }

        for (idx, port) in ports.enumerated() {
            let s = try ServerInstance(
                binary: binary,
                port: port,
                arguments: [
                    "--host=127.0.0.1",
                    "--port=\(port)",
                    "--advertise-host=127.0.0.1",
                    "--advertise-port=\(port)",
                    "--node-name=node-\(idx + 1)",
                    "--store=file://\(storeDir.path)",
                    "--no-journal",
                    "--shard-depth=sessions=2",
                    "--allow-unauthenticated",
                ]
            )
            servers.append(s)
        }

        for s in servers {
            try await s.waitUntilReady(timeout: .seconds(15))
        }

        let seeds = ports.map { ("127.0.0.1", $0) }
        let cluster = try await TremulaClusterClient.connect(seeds: seeds, writeTimeout: .seconds(15))
        defer { cluster.closeSync() }

        // Wait until all 3 nodes are visible in topology
        let joinDeadline = ContinuousClock.now + .seconds(15)
        while cluster.nodes.count < 3 && ContinuousClock.now < joinDeadline {
            try? await Task.sleep(for: .milliseconds(100))
            try? await cluster.refresh()
        }
        XCTAssertEqual(cluster.nodes.count, 3, "Expected all 3 cluster nodes in topology")
        XCTAssertGreaterThan(cluster.epoch, 0)

        // Verify shard-depth routing from cluster topology matches official vectors
        XCTAssertEqual(cluster.router.slotCount, 256)
        XCTAssertEqual(cluster.router.rules["sessions"], 2)
        XCTAssertEqual(cluster.router.slot(for: "sessions.s1.user"), 140)
        XCTAssertEqual(cluster.router.slot(for: "sessions.s2.user"), 165)

        // Durable & replicated writes + read-your-writes stickiness
        let w1 = try await cluster.set("sessions.s1.user", value: "alice", consistency: "durable")
        XCTAssertTrue(w1)
        let w2 = try await cluster.set("sessions.s2.user", value: "bob", consistency: "replicated")
        XCTAssertTrue(w2)
        let r1 = try await cluster.get("sessions.s1.user")
        XCTAssertEqual(r1, "alice")
        let r2 = try await cluster.get("sessions.s2.user")
        XCTAssertEqual(r2, "bob")

        // Multi-slot pipeline across distinct slots
        let pipeResults = try await cluster.pipeline([
            TremulaRequest("set", path: "sessions.s1.count", value: 10, opts: ["consistency": "replicated"]),
            TremulaRequest("incr", path: "sessions.s1.count", value: 5, opts: ["consistency": "replicated"]),
            TremulaRequest("set", path: "sessions.s2.count", value: 20, opts: ["consistency": "durable"]),
            TremulaRequest("get", path: "sessions.s1.count"),
            TremulaRequest("get", path: "sessions.s2.count"),
        ])
        XCTAssertEqual(pipeResults, [.bool(true), .int(15), .bool(true), .int(15), .int(20)])

        // Codable Object Mapping over 3-node cluster
        struct ClusterCartItem: Codable, Equatable {
            let sku: String
            let qty: Int
        }
        struct ClusterSession: Codable, Equatable {
            let user: String
            let views: Int
            let createdAt: Date
            let token: Data
            let tags: Set<String>
            let cart: [ClusterCartItem]

            enum CodingKeys: String, CodingKey {
                case user
                case views
                case createdAt = "created_at"
                case token
                case tags
                case cart
            }
        }

        let clusterCreated = try XCTUnwrap(CBOR.parseRFC3339("2026-04-10T11:30:00Z"))
        let clusterSession = ClusterSession(
            user: "carol",
            views: 0,
            createdAt: clusterCreated,
            token: Data([0xca, 0xfe, 0xba, 0xbe]),
            tags: ["cluster", "swift"],
            cart: [ClusterCartItem(sku: "C-100", qty: 3), ClusterCartItem(sku: "C-200", qty: 1)]
        )
        let cSaved = try await cluster.set("sessions.s3", encodable: clusterSession, consistency: "durable")
        XCTAssertTrue(cSaved)
        let cViews = try await cluster.incr("sessions.s3.views", consistency: "durable")
        XCTAssertEqual(cViews, 1)
        let cDecoded = try await cluster.get("sessions.s3", as: ClusterSession.self)
        XCTAssertEqual(cDecoded?.user, "carol")
        XCTAssertEqual(cDecoded?.views, 1)
        XCTAssertEqual(cDecoded?.createdAt, clusterCreated)
        XCTAssertEqual(cDecoded?.token, Data([0xca, 0xfe, 0xba, 0xbe]))
        XCTAssertEqual(cDecoded?.tags, ["cluster", "swift"])
        XCTAssertEqual(cDecoded?.cart, [ClusterCartItem(sku: "C-100", qty: 3), ClusterCartItem(sku: "C-200", qty: 1)])
        let cMissing = try await cluster.get("sessions.s999", as: ClusterSession.self)
        XCTAssertNil(cMissing)

        // Failover test: kill the primary node holding sessions.s1 (slot 140) and verify automatic retry
        let topoBefore = try await cluster.clusterTopology()
        let slotsArr = try XCTUnwrap(topoBefore["slots"]?.arrayValue)
        let primaryId = try XCTUnwrap(slotsArr[140]["primary"]?.stringValue)
        let primaryNode = try XCTUnwrap(cluster.nodes.first(where: { $0.id == primaryId }))
        let victimIdx = try XCTUnwrap(servers.firstIndex(where: { $0.port == primaryNode.port }))

        servers[victimIdx].stop(force: true)

        // Write and read on the affected slot should succeed automatically via failover retry + write_id
        let newCount = try await cluster.incr("sessions.s1.count", delta: 7, consistency: "durable")
        XCTAssertEqual(newCount, 22)
        let s1After = try await cluster.get("sessions.s1.count", consistency: "primary")
        XCTAssertEqual(s1After, 22)
        let s2After = try await cluster.get("sessions.s2.count")
        XCTAssertEqual(s2After, 20)
    }
}
