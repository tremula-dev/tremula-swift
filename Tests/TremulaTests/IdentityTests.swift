import Foundation
import XCTest
@testable import Tremula

/// What is sent, and how often, as seen by a server that says yes to everything.
final class IdentityTests: XCTestCase {
    private let ada: TremulaValue = ["user": 17]
    /// Another one, which a caller could give by mistake.
    private let wrong: [String: TremulaValue] = ["identity": "bob", "consistency": "primary"]

    func testEverythingOnAConnectionHasTheIdentity() async throws {
        let server = try FakeServer { _ in true }
        defer { server.close() }
        let client = try await TremulaClient.connect(port: server.port)
        defer { client.closeSync() }
        let view = try client.withIdentity(ada)
        await doEverything(view)
        try await doTheRest(view)
        try check(server.take(), files: ["Operations", "ConnectionOperations"])

        // Only this view has it, also at the same time.
        async let mine = view.get("mine")
        async let ours = client.get("ours")
        _ = try await (mine, ours)
        for request in server.take() {
            let identity = request.opts?["identity"]
            XCTAssertEqual(identity, request.path == "mine" ? ada : TremulaValue?.none)
        }
    }

    func testEverythingInAClusterHasTheIdentity() async throws {
        let cluster = try await FakeCluster { _ in true }
        defer { cluster.close() }
        await doEverything(try cluster.client.withIdentity(ada))
        let seen = cluster.server.take()
        try check(seen, files: ["Operations"])
        let call = try XCTUnwrap(seen.first { $0.op == "call" })
        XCTAssertNotNil(call.opts?["write_id"])
        _ = try await cluster.client.get("a")
        XCTAssertEqual(cluster.server.take(), [TremulaRequest("get", path: "a")])
    }

    func testThereIsNoIdentityThatIsNull() async throws {
        let cluster = try await FakeCluster { _ in true }
        defer { cluster.close() }
        let client = try await TremulaClient.connect(port: cluster.server.port)
        defer { client.closeSync() }
        let nobody: Int? = nil
        XCTAssertThrowsError(try client.withIdentity(nil))
        XCTAssertThrowsError(try client.withIdentity(.null))
        XCTAssertThrowsError(try client.withIdentity(encodable: nobody))
        XCTAssertThrowsError(try cluster.client.withIdentity(nil))
        XCTAssertThrowsError(try cluster.client.withIdentity(encodable: nobody))

        // These are something, though.
        let others: [TremulaValue] = [false, 0, "", .array([])]
        for identity in others {
            _ = try await client.withIdentity(identity).get("a")
            XCTAssertEqual(cluster.server.take().first?.opts?["identity"], identity)
        }
        struct User: Encodable {
            let user: Int
        }
        _ = try await client.withIdentity(encodable: User(user: 17)).get("a")
        XCTAssertEqual(cluster.server.take().first?.opts?["identity"], ada)
    }

    func testAViewSaysNothingAboutTheUserInLogs() async throws {
        let cluster = try await FakeCluster { _ in true }
        defer { cluster.close() }
        let client = try await TremulaClient.connect(port: cluster.server.port)
        defer { client.closeSync() }
        let views: [Any] = [try client.withIdentity("secret"), try cluster.client.withIdentity("secret")]
        for view in views {
            var dumped = ""
            dump(view, to: &dumped)
            for text in ["\(view)", String(reflecting: view), dumped] {
                XCTAssertFalse(text.contains("secret"), text)
            }
        }
    }

    func testRepeatedRequestsKeepTheIdentity() async throws {
        let tries = Box(0)
        let cluster = try await FakeCluster { _ in
            tries.update { $0 + 1 } % 2 == 0 ? FakeServer.error("TRYAGAIN") : true
        }
        defer { cluster.close() }
        let view = try cluster.client.withIdentity(ada)
        _ = try await view.get("a")
        _ = try await view.callMethod("a.b")
        _ = try await view.pipeline([TremulaRequest("set", path: "a", value: 1)])
        let seen = cluster.server.take()
        XCTAssertEqual(seen.count, 6)
        for index in stride(from: 0, to: seen.count - 1, by: 2) {
            XCTAssertEqual(seen[index].opts?["identity"], ada)
            // With the same write_id.
            XCTAssertEqual(seen[index], seen[index + 1])
        }
    }

    func testOnlyWhatIsGivenIsSent() async throws {
        let server = try FakeServer { $0.op == "plugin.prune" ? ["deleted": ["d"]] : ["digest": "d"] }
        defer { server.close() }
        let client = try await TremulaClient.connect(port: server.port)
        defer { client.closeSync() }
        try await client.pluginAttach(pattern: "a.*", name: "x")
        try await client.pluginAttach(
            pattern: "a.*", name: "x", component: "c", settings: "s", report: false,
            instructions: 5, isolated: false, force: true
        )
        try await client.pluginRollBack(pattern: "a.*", name: "x")
        _ = try await client.gateCheck()
        let digest = try await client.pluginPut(Data([1, 2]))
        XCTAssertEqual(digest, "d")
        let pruned = try await client.pluginPrune()
        XCTAssertEqual(pruned, ["d"])

        let seen = server.take()
        let base: [String: TremulaValue] = ["pattern": "a.*", "name": "x"]
        XCTAssertEqual(seen[0], TremulaRequest("plugin.attach", opts: base))
        var full = base
        full["component"] = "c"
        full["settings"] = "s"
        full["mode"] = "enforce"
        full["instructions"] = 5
        full["isolated"] = false
        full["force"] = true
        XCTAssertEqual(seen[1], TremulaRequest("plugin.attach", opts: full))
        XCTAssertEqual(seen[2], rollBack)
        XCTAssertEqual(seen[3], TremulaRequest("gate.check", path: ".", opts: ["examples": 20]))
        XCTAssertEqual(seen[4], TremulaRequest("plugin.put", value: .bytes(Data([1, 2]))))
    }

    // MARK: - What must not be done twice

    private let rollBack = TremulaRequest(
        "plugin.attach", opts: ["pattern": "a.*", "name": "x", "former": true]
    )
    private let get = TremulaRequest("get", path: "a")

    func testGoingBackIsNeverRepeated() async throws {
        let cluster = try await FakeCluster(writeTimeout: .milliseconds(300)) { _ in FakeServer.error("TRYAGAIN") }
        defer { cluster.close() }
        let client = cluster.client
        let view = try client.withIdentity("ann")
        func isSentOnce(line: UInt = #line, _ action: () async throws -> Void) async {
            await assertThrows("TRYAGAIN", line: line, action)
            let sent = cluster.server.take().filter { $0.op == "plugin.attach" }
            XCTAssertEqual(sent.count, 1, line: line)
        }
        let (rollBack, get) = (rollBack, get)
        await isSentOnce { try await client.pluginRollBack(pattern: "a.*", name: "x") }
        await isSentOnce { _ = try await client.call(rollBack) }
        await isSentOnce { _ = try await view.call(rollBack) }
        await isSentOnce { _ = try await client.pipeline([rollBack]) }
        await isSentOnce { _ = try await client.pipeline([get, rollBack, get]) }
        // Attaching can be repeated, because it changes nothing the second time.
        await assertThrows("TRYAGAIN") { try await client.pluginAttach(pattern: "a.*", name: "x") }
        XCTAssertEqual(cluster.server.take().count, TremulaClusterClient.readAttempts)
    }

    func testAChangeOfPluginsStaysWhileOthersAreRepeated() async throws {
        for op in ["plugin.attach", "plugin.detach", "plugin.prune"] {
            for code in ["TRYAGAIN", "BADPLUGIN", nil] {
                let tries = Box(0)
                let cluster = try await FakeCluster { request in
                    if request.op == "set" {
                        return tries.update { $0 + 1 } == 0 ? FakeServer.error("TRYAGAIN") : 5
                    }
                    guard let code, request.opts?["former"] == nil else { return "done" }
                    return FakeServer.error(code)
                }
                defer { cluster.close() }
                let change = TremulaRequest(op, opts: ["pattern": "a.*", "name": "x"])
                let requests = [change, rollBack, TremulaRequest("set", path: "a", value: 1)]
                if let code {
                    await assertThrows(code) { _ = try await cluster.client.pipeline(requests) }
                } else {
                    let results = try await cluster.client.pipeline(requests)
                    XCTAssertEqual(results, ["done", "done", 5])
                }
                XCTAssertEqual(cluster.server.take().map(\.op), [op, "plugin.attach", "set", "set"])
            }
        }
    }

    func testAChangeOfPluginsIsNotRepeatedAfterALostConnection() async throws {
        let cluster = try await FakeCluster { _ in FakeServer.hangUp }
        defer { cluster.close() }
        let client = cluster.client
        let changes = [rollBack, TremulaRequest("plugin.detach"), TremulaRequest("plugin.prune")]
        for change in changes {
            do {
                _ = try await client.pipeline([change])
                XCTFail("Expected an error")
            } catch TremulaError.io {
            }
            XCTAssertEqual(cluster.server.take().count, 1)
        }
        await assertThrows { try await client.pluginRollBack(pattern: "a.*", name: "x") }
        XCTAssertEqual(cluster.server.take().count, 1)
        await assertThrows { _ = try await client.pluginList() }
        XCTAssertGreaterThan(cluster.server.take().count, 1)
    }

    func testOneNodeChangesThePluginsOfAPipeline() async throws {
        let cluster = try await FakeCluster(nodes: 3) { _ in true }
        defer { cluster.close() }
        var used = Set<Int>()
        for round in 0..<20 {
            var requests = ["plugin.put", "plugin.attach", "plugin.list", "plugin.prune"].map { TremulaRequest($0) }
            requests.insert(rollBack, at: 2)
            // This has another way to a node.
            let others = round % 2 == 0 ? [TremulaRequest("flush")] : [get]
            _ = try await cluster.client.pipeline(others + requests + others)
            for server in cluster.servers {
                let seen = server.take().filter { $0.op.hasPrefix("plugin.") }
                guard !seen.isEmpty else { continue }
                used.insert(server.port)
                XCTAssertEqual(seen, requests)
            }
        }
        XCTAssertGreaterThan(used.count, 1, "any node will do")
    }

    // MARK: - All operations

    private func check(_ seen: [TremulaRequest], files: [String]) throws {
        let ops = Set(seen.map(\.op))
        let missing = try knownOperations(files).subtracting(ops)
        XCTAssertEqual(missing, [], "not tried")
        XCTAssertGreaterThan(ops.count, 80)
        // Ending a subscription is up to the connection, not to whoever has it.
        for request in seen where request.op != "unsubscribe" {
            XCTAssertEqual(request.opts?["identity"], ada, "\(request)")
            if request.op == "batch" {
                XCTAssertEqual(request.value, [["get", "a"]])
            }
            if request.op.hasPrefix("raw") {
                XCTAssertEqual(request.opts?["consistency"], "primary")
            }
        }
    }

    /// The names of all operations in the source, so that this fails if a new one isn't tried here.
    private func knownOperations(_ files: [String]) throws -> Set<String> {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var ops = Set<String>()
        for file in files {
            let source = root.appendingPathComponent("Sources/Tremula/\(file).swift")
            let parts = try String(contentsOf: source, encoding: .utf8).components(separatedBy: "\"")
            for (before, text) in zip(parts, parts.dropFirst()) {
                if before.hasSuffix("call(") || before.hasSuffix("TremulaRequest(") {
                    ops.insert(text)
                }
            }
        }
        return ops
    }

    /// Everything that all clients can do. The answers are of the wrong type for most of it, which doesn't matter.
    private func doEverything(_ c: some TremulaOperations) async {
        let one: [TremulaValue] = [1]
        let requests = [TremulaRequest("piped", path: "a", opts: wrong), TremulaRequest("set", path: "b", value: 1)]
        _ = try? await c.call("raw", path: "a", opts: wrong)
        _ = try? await c.call(TremulaRequest("raw.request", opts: wrong))
        _ = try? await c.pipeline(requests)
        _ = try? await c.hello()
        _ = try? await c.ping()
        _ = try? await c.info()
        _ = try? await c.metrics()
        _ = try? await c.dbsize()
        _ = try? await c.flush()
        _ = try? await c.save(all: true)
        _ = try? await c.memoryUsage("a")
        _ = try? await c.memoryStats()
        _ = try? await c.memoryTop()
        _ = try? await c.shardSetDepth("a", depth: 2)
        _ = try? await c.shardDelDepth("a")
        _ = try? await c.shardRules()
        _ = try? await c.shardRoute("a")
        _ = try? await c.shardStats()
        _ = try? await c.clusterTopology()
        _ = try? await c.clusterDrain()
        _ = try? await c.clusterUpgrade()
        _ = try? await c.get("a")
        _ = try? await c.get("a", as: Int.self)
        _ = try? await c.getMeta("a")
        _ = try? await c.set("a", value: 1)
        _ = try? await c.set("a", encodable: ["b": 1], ttlMs: 5)
        _ = try? await c.merge("a", value: ["b": 1])
        _ = try? await c.merge("a", encodable: ["b": 1])
        _ = try? await c.del("a")
        _ = try? await c.exists("a")
        _ = try? await c.type("a")
        _ = try? await c.children()
        _ = try? await c.incr("a")
        _ = try? await c.decr("a")
        _ = try? await c.incrFloat("a", delta: 1.5)
        _ = try? await c.toggle("a")
        _ = try? await c.expire("a", ttlMs: 5)
        _ = try? await c.persist("a")
        _ = try? await c.touch("a")
        _ = try? await c.pttl("a")
        _ = try? await c.ttl("a")
        _ = try? await c.batch([get])
        _ = try? await c.leaseAcquire("a", ttlMs: 5, owner: "me")
        _ = try? await c.leaseRenew("a", fence: 1, ttlMs: 5)
        _ = try? await c.leaseRelease("a", fence: 1)
        _ = try? await c.listPush("a", values: one)
        _ = try? await c.listPop("a")
        _ = try? await c.listRange("a")
        _ = try? await c.listLen("a")
        _ = try? await c.setAdd("a", members: one)
        _ = try? await c.setRem("a", members: one)
        _ = try? await c.setMembers("a")
        _ = try? await c.setIsMember("a", member: 1)
        _ = try? await c.setCard("a")
        _ = try? await c.zsetAdd("a", member: 1, score: 1)
        _ = try? await c.zsetRem("a", members: one)
        _ = try? await c.zsetScore("a", member: 1)
        _ = try? await c.zsetRank("a", member: 1)
        _ = try? await c.zsetRange("a")
        _ = try? await c.zsetRangeByScore("a")
        _ = try? await c.zsetIncr("a", member: 1, delta: 1)
        _ = try? await c.zsetCard("a")
        _ = try? await c.zsetPopMin("a")
        _ = try? await c.zsetPopMax("a")
        _ = try? await c.streamAdd("a", payload: 1)
        _ = try? await c.streamRange("a")
        _ = try? await c.streamLen("a")
        _ = try? await c.streamTrim("a", maxLen: 1)
        _ = try? await c.streamGroupCreate("a", group: "g")
        _ = try? await c.streamGroupRead("a", group: "g", consumer: "c")
        _ = try? await c.streamGroupAck("a", group: "g", ids: ["1-1"])
        _ = try? await c.streamGroupPending("a", group: "g")
        _ = try? await c.bloomAdd("a", items: one)
        _ = try? await c.bloomExists("a", item: 1)
        _ = try? await c.bloomInfo("a")
        _ = try? await c.hllAdd("a", items: one)
        _ = try? await c.hllCount("a")
        _ = try? await c.hllMerge("a", sources: ["b"])
        _ = try? await c.tsAdd("a", value: 1)
        _ = try? await c.tsRange("a")
        _ = try? await c.tsLatest("a")
        _ = try? await c.tsAggregate("a", bucketMs: 5)
        _ = try? await c.tsLen("a")
        _ = try? await c.bitGet("a", offset: 1)
        _ = try? await c.bitSet("a", offset: 1, value: 1)
        _ = try? await c.bitCount("a")
        _ = try? await c.bitOp("a", op: "and", sources: ["b"])
        _ = try? await c.indexCreate(name: "i", prefix: "a", field: "f")
        _ = try? await c.indexDrop(name: "i")
        _ = try? await c.indexList()
        _ = try? await c.indexQuery(name: "i", value: 1)
        _ = try? await c.callMethod("a.b")
        _ = try? await c.gateCheck()
        _ = try? await c.pluginPut(Data([1]))
        _ = try? await c.pluginAttach(pattern: "a.*", name: "x")
        _ = try? await c.pluginRollBack(pattern: "a.*", name: "x")
        _ = try? await c.pluginDetach(pattern: "a.*", name: "x")
        _ = try? await c.pluginList()
        _ = try? await c.pluginPrune()
    }

    /// What only a single connection can do.
    private func doTheRest(_ c: IdentifiedTremulaClient) async throws {
        let plan = Data("PI".utf8)
        _ = try await c.call(TremulaRequest("raw.flagged", opts: wrong), forwarded: true)
        _ = try await c.call("raw.timed", opts: wrong, timeout: .seconds(5))
        try await c.sendNoReply("raw.unanswered", opts: wrong)
        _ = try await c.call("raw.planned", planBytes: plan, opts: wrong)
        _ = try? await c.preparePath("a")
        _ = try? await c.preparePath(planBytes: plan)
        _ = try? await c.get(planBytes: plan)
        _ = try? await c.set(planBytes: plan, value: 1)
        _ = try? await c.del(planBytes: plan)
        _ = try? await c.exists(planBytes: plan)
        _ = try? await c.incr(planBytes: plan)
        _ = try await c.watch("a")
        _ = try await c.streamFollow("a")
        let query = try await c.liveQuery("a")
        try await c.unsubscribe(query)
        _ = try await c.subscribe(TremulaRequest("watch", path: "a", opts: wrong))
    }
}
