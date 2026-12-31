import Foundation
import XCTest
@testable import Tremula

/// Identities, methods, gates and plugins of a real server, with one node and with several.
final class GateTests: XCTestCase {
    func testPluginsOfOneNode() async throws {
        try await withClient { try await attachReportRollBackDetachAndPrune($0) }
    }

    func testPluginsOfACluster() async throws {
        try await withCluster { client, _ in try await attachReportRollBackDetachAndPrune(client) }
    }

    func testMethodsOfOneNode() async throws {
        try await withClient { try await callMethods($0, ann: $0.withIdentity("ann")) { try $0.withIdentity($1) } }
    }

    func testMethodsOfACluster() async throws {
        try await withCluster { client, _ in
            try await callMethods(client, ann: client.withIdentity("ann")) { try $0.withIdentity($1) }
        }
    }

    func testAGateOfOneNodeDecidesByTheIdentity() async throws {
        try await withClient {
            try await decideByTheIdentity($0, ann: $0.withIdentity("ann"), bob: $0.withIdentity("bob"))
        }
    }

    func testAGateOfAClusterDecidesByTheIdentity() async throws {
        try await withCluster { client, _ in
            try await decideByTheIdentity(client, ann: client.withIdentity("ann"), bob: client.withIdentity("bob"))
        }
    }

    func testSubscriptionsOfOneNodeShowOnlyWhatIsAllowed() async throws {
        try await withClient { try await showOnlyWhatIsAllowed($0, prepared: $0) }
    }

    func testSubscriptionsOfAClusterShowOnlyWhatIsAllowed() async throws {
        try await withCluster { client, port in
            let single = try await TremulaClient.connect(port: port)
            defer { single.closeSync() }
            try await showOnlyWhatIsAllowed(single, prepared: client)
        }
    }

    // MARK: - What is the same with one node and several

    private func attachReportRollBackDetachAndPrune(_ app: some TremulaOperations) async throws {
        try await app.set("orders.bad", value: ["state": "unknown"])
        let component = try await app.pluginPut(fixture("gatekeeper"))
        let settings = try await app.pluginPut(Data("rules".utf8))
        XCTAssertEqual(component.count, 64)

        await assertThrows("BADPLUGIN") { try await app.pluginAttach(pattern: "orders.*", name: "rules") }
        let attached = try await app.pluginAttach(
            pattern: "orders.*", name: "rules", component: component, settings: settings, report: true
        )
        XCTAssertEqual(attached["changed"], true)
        XCTAssertEqual(attached["unconfirmed"], .array([]))
        var modes = try await self.modes(app)
        XCTAssertEqual(modes, ["rules": "report"])
        let checked = try await app.gateCheck()
        XCTAssertEqual(checked["checked"], 1)
        XCTAssertEqual(checked["failed"], 0)
        // It only counts.
        try await app.set("orders.bad.note", value: "x")

        let names = try await app.pluginPut(Data("name".utf8))
        do {
            try await app.pluginAttach(pattern: "orders.*", name: "rules", settings: names, report: false)
            XCTFail("Expected INVALIDDATA")
        } catch let error as TremulaError {
            XCTAssertEqual(error.code, "INVALIDDATA")
            XCTAssertTrue(error.detail.contains("orders.bad"), error.detail)
        }
        let forced = try await app.pluginAttach(
            pattern: "orders.*", name: "rules", settings: names, report: false, force: true
        )
        XCTAssertEqual(forced["before"]?["refused"], 1)
        let found = try await app.gateCheck("orders", examples: 1)
        XCTAssertEqual(found["refused"], 1)
        XCTAssertEqual(found["problems"]?[0]?["path"], "orders.bad")
        await assertThrows("REFUSED") { try await app.set("orders.bad.note", value: "y") }

        let back = try await app.pluginRollBack(pattern: "orders.*", name: "rules")
        XCTAssertEqual(back["changed"], true)
        modes = try await self.modes(app)
        XCTAssertEqual(modes, ["rules": "report"])
        let detached = try await app.pluginDetach(pattern: "orders.*", name: "rules")
        XCTAssertEqual(detached["unconfirmed"], .array([]))
        modes = try await self.modes(app)
        XCTAssertEqual(modes, [:])
        let deleted = try await app.pluginPrune()
        XCTAssertEqual(deleted.sorted(), [component, settings, names].sorted())
        let nothing = try await app.pluginPrune()
        XCTAssertEqual(nothing, [])
    }

    private func callMethods<App: TremulaOperations>(
        _ app: App,
        ann: some TremulaOperations,
        identify: (App, TremulaValue) throws -> some TremulaOperations
    ) async throws {
        await assertThrows("NOCLASS") { try await app.callMethod("probe.p1.incr") }
        let component = try await app.pluginPut(fixture("probe"))
        try await app.pluginAttach(pattern: "probe.*", name: "probe", component: component)
        for index in 0..<6 {
            let path = "probe.p\(index)"
            let first = try await app.callMethod("\(path).incr")
            XCTAssertEqual(first, 1)
            let second = try await app.callMethod("\(path).incr", consistency: "eventual")
            XCTAssertEqual(second, 2)
            let arguments: [String: TremulaValue] = ["a": [1, "x"]]
            let echo = try await app.callMethod("\(path).echo", arguments: arguments)
            XCTAssertEqual(echo, .map(arguments))
            let nobody = try await app.callMethod("\(path).who")
            XCTAssertEqual(nobody, .null)
            let somebody = try await ann.callMethod("\(path).who")
            XCTAssertEqual(somebody, "ann")
            let number = try await app.get("\(path).number", consistency: "primary")
            XCTAssertEqual(number, 2)
        }
        await assertThrows("REFUSED") { try await app.callMethod("probe.p1.change_and_refuse") }
        let identities: [TremulaValue] = [0, "", false, ["id": 1, "roles": ["a"]]]
        for identity in identities {
            let who = try await identify(app, identity).callMethod("probe.p1.who")
            XCTAssertEqual(who, identity)
        }
        // The server has no batches with calls.
        let call = TremulaRequest("call", path: "probe.p1.incr")
        await assertThrows("BADREQUEST") { _ = try await app.batch([call]) }
    }

    private struct Order: Codable {
        var state = "new"
        var owner = "ann"
        var secret = 7
        var x = 1
    }

    private func decideByTheIdentity(
        _ app: some TremulaOperations,
        ann: some TremulaOperations,
        bob: some TremulaOperations
    ) async throws {
        try await attachRules(app)
        for index in 0..<6 {
            let order = "orders.o\(index)"
            try await app.set(order, encodable: Order())
            try await isAllowed(app, order)
            try await isAllowed(ann, order)

            let write = TremulaRequest("set", path: "\(order).x", value: 2)
            let asAnn = TremulaRequest("set", path: "\(order).x", value: 2, opts: ["identity": "ann"])
            let pair = [TremulaRequest("ping"), write]
            let primary = "primary"
            await assertThrows("DENIED") { _ = try await bob.get("\(order).secret", consistency: primary) }
            await assertThrows("DENIED") { _ = try await bob.get(order, as: Order.self, consistency: primary) }
            await assertThrows("DENIED") { try await bob.set("\(order).x", value: 2) }
            await assertThrows("DENIED") { try await bob.set("\(order).x", encodable: 2) }
            await assertThrows("DENIED") { _ = try await bob.call(asAnn) }
            await assertThrows("DENIED") { _ = try await bob.batch([write]) }
            await assertThrows("DENIED") { _ = try await bob.pipeline(pair) }
            let other = try await bob.get("\(order).x", consistency: primary)
            XCTAssertEqual(other, 1)
        }
        // One pipeline for several slots.
        let writes = (0..<6).map { TremulaRequest("set", path: "orders.o\($0).x", value: 3) }
        await assertThrows("DENIED") { _ = try await bob.pipeline(writes) }
        let level: [String: TremulaValue] = ["consistency": "primary"]
        let reads = (0..<6).map { TremulaRequest("get", path: "orders.o\($0).x", opts: level) }
        let values = try await app.pipeline(reads)
        XCTAssertEqual(values, Array(repeating: 1, count: 6))

        await assertThrows("REFUSED") { try await app.set("orders.o1.state", value: "sent") }
        await assertThrows("NOPERM") { _ = try await bob.pluginList() }
        await assertThrows("NOPERM") { _ = try await bob.gateCheck() }
        let hello = try await bob.hello()
        XCTAssertEqual(hello["server"], "tremula")
    }

    private func isAllowed(_ client: some TremulaOperations, _ order: String) async throws {
        try await client.set("\(order).note", value: "here")
        let secret = try await client.get("\(order).secret", consistency: "primary")
        XCTAssertEqual(secret, 7)
        _ = try await client.batch([TremulaRequest("set", path: "\(order).x", value: 1)])
        let read = TremulaRequest("get", path: "\(order).x", opts: ["consistency": "primary"])
        let values = try await client.pipeline([read])
        XCTAssertEqual(values, [1])
    }

    private func showOnlyWhatIsAllowed(_ client: TremulaClient, prepared app: some TremulaOperations) async throws {
        try await attachRules(app)
        try await app.set("orders.o1", encodable: Order())
        try await app.set("orders.o2", encodable: Order())
        let bob = try client.withIdentity("bob")
        let handle = try await bob.preparePath("orders.o1.secret")
        let secret = try await client.get(planBytes: handle, consistency: "primary")
        XCTAssertEqual(secret, 7)
        await assertThrows("DENIED") { _ = try await bob.get(planBytes: handle, consistency: "primary") }
        await assertThrows("DENIED") { _ = try await bob.liveQuery("orders.o1.secret") }

        try await bob.sendNoReply("set", path: "orders.o1.x", value: 9)
        let kept = try await client.get("orders.o1.x", consistency: "primary")
        XCTAssertEqual(kept, 1)

        let his = try await bob.watch("orders")
        let everything = try await client.watch("orders")
        let query = try await bob.liveQuery("orders.o2.x")
        let wait = Duration.seconds(5)
        let initial = await query.next(timeout: wait)
        XCTAssertEqual(initial?["event"], "initial")
        try await client.set("orders.o1.secret", value: 8)
        try await client.set("orders.o2.x", value: 5)
        let first = await everything.next(timeout: wait)
        XCTAssertEqual(first?["path"], "orders.o1.secret")
        let second = await everything.next(timeout: wait)
        XCTAssertEqual(second?["path"], "orders.o2.x")
        let seen = await his.next(timeout: wait)
        XCTAssertEqual(seen?["path"], "orders.o2.x")
        let update = await query.next(timeout: wait)
        XCTAssertEqual(update?["value"], 5)
        for subscription in [his, query] {
            let ended = try await bob.unsubscribe(subscription)
            XCTAssertTrue(ended)
        }
    }

    // MARK: - Helpers

    /// Attaches the gate that lets only the owner of an order write, or read its secret.
    private func attachRules(_ app: some TremulaOperations) async throws {
        let component = try await app.pluginPut(fixture("gatekeeper"))
        let settings = try await app.pluginPut(Data("rules".utf8))
        try await app.pluginAttach(pattern: "orders.*", name: "rules", component: component, settings: settings)
    }

    private func modes(_ app: some TremulaOperations) async throws -> [String: String] {
        let plugins = try await app.pluginList()["plugins"]?.arrayValue ?? []
        var modes = [String: String]()
        for plugin in plugins {
            modes[plugin["name"]?.stringValue ?? ""] = plugin["mode"]?.stringValue
        }
        return modes
    }

    /// These are from `spec/objects` of the server, where their source is.
    private func fixture(_ name: String) throws -> Data {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        return try Data(contentsOf: directory.appendingPathComponent("Fixtures/\(name).wasm"))
    }

    private func withClient(_ body: (TremulaClient) async throws -> Void) async throws {
        try await withServers(1) { ports in
            let client = try await TremulaClient.connect(port: ports[0])
            defer { client.closeSync() }
            try await body(client)
        }
    }

    private func withCluster(_ body: (TremulaClusterClient, Int) async throws -> Void) async throws {
        try await withServers(3) { ports in
            let seeds = ports.map { ("127.0.0.1", $0) }
            let client = try await TremulaClusterClient.connect(seeds: seeds, writeTimeout: .seconds(15))
            defer { client.closeSync() }
            try await body(client, ports[0])
        }
    }

    private func withServers(_ count: Int, _ body: ([Int]) async throws -> Void) async throws {
        // No default as in the other tests, because an older server doesn't have any of this.
        guard let path = ProcessInfo.processInfo.environment["TREMULA_BIN"],
              FileManager.default.isExecutableFile(atPath: path)
        else {
            throw XCTSkip("TREMULA_BIN is not set; skipping live integration tests.")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tremula-swift-gates-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var servers = [ServerInstance]()
        defer { servers.forEach { $0.stop(force: true) } }
        var ports = Set<Int>()
        while ports.count < count {
            ports.insert(try allocateEphemeralPort())
        }
        for port in ports {
            var arguments = ["--host=127.0.0.1", "--port=\(port)", "--node-name=node\(port)"]
            arguments.append("--store=file://\(directory.path)/store")
            arguments += ["--no-journal", "--workers=2", "--slots=16", "--failover-timeout=500"]
            arguments += ["--shard-depth=orders=2", "--shard-depth=probe=2", "--allow-unauthenticated"]
            servers.append(try ServerInstance(binary: URL(fileURLWithPath: path), port: port, arguments: arguments))
        }
        for server in servers {
            try await server.waitUntilReady()
        }
        let known = servers.map(\.port)
        try await wait(for: known) { topology in
            let slots = topology["slots"]?.arrayValue ?? []
            let isServed = !slots.contains { $0["primary"]?.isNull != false }
            return isServed && topology["nodes"]?.mapValue?.count == count
        }
        // The storage format that plugins need. The other nodes hear of it a bit later.
        let client = try await TremulaClient.connect(port: known[0])
        _ = try await client.clusterUpgrade()
        await client.close()
        try await wait(for: known) { $0["format"] == 2 }
        try await body(known)
    }

    /// Waits until that is so for each node.
    private func wait(for ports: [Int], _ condition: ([String: TremulaValue]) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        for port in ports {
            let client = try await TremulaClient.connect(port: port)
            defer { client.closeSync() }
            while !condition(try await client.clusterTopology()) {
                guard ContinuousClock.now < deadline else { throw TremulaError.timeout }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}
