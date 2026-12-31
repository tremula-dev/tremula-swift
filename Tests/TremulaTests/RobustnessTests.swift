import Foundation
import XCTest
@testable import Tremula

/// Callers that give up, connections that break, and clients that are closed.
final class RobustnessTests: XCTestCase {
    func testWaitingTogetherForAConnectionKeepsIt() async throws {
        let cluster = try await FakeCluster { _ in true }
        defer { cluster.close() }
        let before = cluster.server.connections
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<50 {
                group.addTask { _ = try await cluster.client.get("a") }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(cluster.server.connections, before + 1)
        XCTAssertEqual(cluster.server.take().count, 50)
    }

    func testAClosedClusterClientOpensNoConnection() async throws {
        let cluster = try await FakeCluster(writeTimeout: nil) { _ in nil }
        defer { cluster.close() }
        let client = cluster.client
        // One of them is waiting for its answer, or even for a connection.
        let write = Task { try await client.set("a", value: 1) }
        let read = Task { try await client.get("a") }
        try await Task.sleep(for: .milliseconds(30))
        await client.close()
        await assertThrows { _ = try await write.value }
        await assertThrows { _ = try await read.value }

        let before = cluster.server.connections
        let late = Task {
            let requests = [TremulaRequest("get", path: "a"), TremulaRequest("set", path: "a", value: 1)]
            await assertThrows { _ = try await client.get("a") }
            await assertThrows { _ = try await client.set("a", value: 1) }
            await assertThrows { _ = try await client.pipeline(requests) }
            await assertThrows { try await client.refresh() }
        }
        await late.value
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(cluster.server.connections, before)
    }

    func testAConnectionThatIsReadyTooLateIsClosed() async throws {
        for delay in 0..<20 {
            let cluster = try await FakeCluster(writeTimeout: nil) { _ in true }
            let client = cluster.client
            let read = Task { try await client.get("a") }
            try await Task.sleep(for: .microseconds(delay * 40))
            await client.close()
            _ = try? await read.value
            let connections = cluster.server.connections
            await assertThrows { _ = try await client.get("late") }
            // What was sent just before may arrive only now.
            try await Task.sleep(for: .milliseconds(10))
            XCTAssertEqual(cluster.server.take().filter { $0.path == "late" }.count, 0)
            XCTAssertLessThanOrEqual(cluster.server.connections, connections + 1)
            cluster.server.close()
        }
    }

    func testAWriteIsNotRepeatedForSomebodyWhoGaveUp() async throws {
        let cluster = try await FakeCluster(writeTimeout: nil) { _ in FakeServer.error("TRYAGAIN") }
        defer { cluster.close() }
        let client = cluster.client
        let write = Task { try await client.set("a", value: 1) }
        try await Task.sleep(for: .milliseconds(50))
        write.cancel()
        do {
            _ = try await write.value
            XCTFail("Expected an error")
        } catch {
            XCTAssertTrue(error is CancellationError || (error as? TremulaError)?.code == "TRYAGAIN", "\(error)")
        }
        _ = cluster.server.take()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(cluster.server.take().count, 0)
    }

    func testNotSentIsOnlySaidIfNothingWasSent() async throws {
        let requests = [TremulaRequest("set", path: "a", value: 1)]
        for kind in 0..<3 {
            // The first attempt arrives, and then there is no server any more.
            let server = Box<FakeServer?>(nil)
            let cluster = try await FakeCluster(writeTimeout: .milliseconds(300)) { _ in
                server.value?.close()
                return FakeServer.hangUp
            }
            server.value = cluster.server
            defer { cluster.client.closeSync() }
            do {
                switch kind {
                case 0: _ = try await cluster.client.set("a", value: 1)
                case 1: _ = try await cluster.client.pipeline(requests)
                default: _ = try await cluster.client.get("a")
                }
                XCTFail("Expected an error")
            } catch TremulaError.io {
                XCTAssertEqual(cluster.server.take().count, 1)
            }
            await cluster.client.close()
            // Nothing was sent of this.
            do {
                _ = try await cluster.client.pipeline(requests)
                XCTFail("Expected an error")
            } catch TremulaError.notSent {
            }
        }
        let sent = TremulaError.notSent("x").unlessSent(true)
        XCTAssertEqual(sent, .io("x"))
    }

    func testAClosedClientSaysThatSomethingWasSent() async throws {
        let cluster = try await FakeCluster(writeTimeout: nil) { _ in FakeServer.error("TRYAGAIN") }
        defer { cluster.close() }
        let client = cluster.client
        let write = Task { try await client.set("a", value: 1) }
        while cluster.server.take().isEmpty {
            try await Task.sleep(for: .milliseconds(1))
        }
        await client.close()
        do {
            _ = try await write.value
            XCTFail("Expected an error")
        } catch TremulaError.notSent {
            XCTFail("It was sent")
        } catch {
        }
    }

    func testIdsAreNotUsedAgainBeforeTheReply() async throws {
        let transport = SilentTransport()
        let client = TremulaClient(transport: transport)
        defer { client.closeSync() }
        let given = [
            Task { _ = try await client.get("late") },
            Task { _ = try await client.watch("late") },
        ]
        while transport.ids(of: "late").count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        for task in given {
            task.cancel()
            await assertThrows { try await task.value }
        }
        // All ids that there are, more than once.
        let pings = Array(repeating: TremulaRequest("ping"), count: 13_000)
        for _ in 0..<11 {
            let results = try await client.pipeline(pings)
            XCTAssertEqual(results.count, pings.count)
        }
        let late = transport.ids(of: "late")
        XCTAssertEqual(late.count, 2)
        XCTAssertTrue(late.isDisjoint(with: transport.answered))
    }

    func testASubscriptionThatIsGivenUpIsEnded() async throws {
        let server = try FakeServer { $0.op == "watch" ? nil : true }
        defer { server.close() }
        let client = try await TremulaClient.connect(port: server.port)
        defer { client.closeSync() }
        let watch = Task { try await client.watch("a") }
        while server.take().isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        watch.cancel()
        await assertThrows { _ = try await watch.value }
        var seen = [TremulaRequest]()
        for _ in 0..<200 where seen.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
            seen = server.take()
        }
        XCTAssertEqual(seen, [TremulaRequest("unsubscribe", value: 1)])
    }

    // MARK: - Frames that are cut off

    func testNothingFollowsAFrameThatIsCutOff() async throws {
        let transport = StuckTransport()
        let client = TremulaClient(transport: transport)
        let large = Task { try await client.set("FIRST", value: .string(String(repeating: "x", count: 10_000))) }
        await transport.waitUntilStuck()
        let others = requests(of: client)
        try await Task.sleep(for: .milliseconds(50))
        transport.continueWriting(fails: true)

        await assertThrows { _ = try await large.value }
        for other in others {
            await assertThrows { try await other.value }
        }
        XCTAssertTrue(client.isClosed)
        XCTAssertEqual(transport.written.count, StuckTransport.partSize)
        XCTAssertNil(transport.written.range(of: Data("SECOND".utf8)))
    }

    func testAFrameIsCompletedAlthoughItsCallerGaveUp() async throws {
        let transport = StuckTransport()
        let client = TremulaClient(transport: transport)
        let large = Task { try await client.set("FIRST", value: .string(String(repeating: "x", count: 10_000))) }
        await transport.waitUntilStuck()
        let others = requests(of: client)
        try await Task.sleep(for: .milliseconds(50))
        large.cancel()
        await assertThrows { _ = try await large.value }
        transport.continueWriting(fails: false)

        // One for each request, and two for the pipeline.
        var frames = [Frame]()
        for _ in 0..<200 where frames.count < 6 {
            try await Task.sleep(for: .milliseconds(10))
            frames = try transport.frames()
        }
        XCTAssertEqual(frames.count, 6)
        for (index, frame) in frames.enumerated() {
            let request = try TremulaRequest.fromValue(CBOR.decode(frame.payload))
            XCTAssertEqual(request.path, index == 0 ? "FIRST" : "SECOND")
        }
        client.closeSync()
        for other in others {
            _ = try? await other.value
        }
    }

    /// All kinds of requests.
    private func requests(of client: TremulaClient) -> [Task<Void, any Error>] {
        let second = TremulaRequest("get", path: "SECOND")
        return [
            Task { _ = try await client.call(second) },
            Task { _ = try await client.pipeline([second, second]) },
            Task { try await client.sendNoReply("del", path: "SECOND") },
            Task { _ = try await client.watch("SECOND") },
        ]
    }
}

/// Waits in the middle of the first frame.
private final class StuckTransport: TremulaTransport, @unchecked Sendable {
    static let partSize = 1_000

    private let lock = NSLock()
    private let goOn = DispatchSemaphore(value: 0)
    private let end = DispatchSemaphore(value: 0)
    private var bytes = Data()
    private var isClosed = false
    private var fails = false

    var written: Data {
        lock.withLock { bytes }
    }

    func waitUntilStuck() async {
        while written.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func continueWriting(fails: Bool) {
        lock.withLock { self.fails = fails }
        goOn.signal()
    }

    func frames() throws -> [Frame] {
        var rest = written
        var frames = [Frame]()
        while rest.count >= Frame.headerSize {
            let header = [UInt8](rest.prefix(Frame.headerSize))
            let size = Frame.headerSize + (try Frame.decodeHeader(header[...])).payloadLength
            guard rest.count >= size else { break }
            frames.append(try Frame.decode(Data(rest.prefix(size))))
            rest = Data(rest.dropFirst(size))
        }
        return frames
    }

    func readSome(into buffer: UnsafeMutableRawPointer, maxLength: Int) throws -> Int {
        end.wait()
        return 0
    }

    func writeAll(_ data: Data) throws {
        let isFirst = try lock.withLock {
            if isClosed { throw TremulaError.io("Connection closed") }
            defer { bytes.append(bytes.isEmpty ? data.prefix(Self.partSize) : data) }
            return bytes.isEmpty
        }
        guard isFirst else { return }
        goOn.wait()
        try lock.withLock {
            if fails { throw TremulaError.io("on purpose") }
            bytes.append(data.dropFirst(Self.partSize))
        }
    }

    func close() {
        lock.withLock { isClosed = true }
        end.signal()
    }
}

/// Answers everything except for what has the path `late`.
private final class SilentTransport: TremulaTransport, @unchecked Sendable {
    private let condition = NSCondition()
    private var replies = Data()
    private var isClosed = false
    private var idsByPath: [String: Set<UInt16>] = [:]
    private var answeredIds = Set<UInt16>()

    func ids(of path: String) -> Set<UInt16> {
        condition.withLock { idsByPath[path] ?? [] }
    }

    var answered: Set<UInt16> {
        condition.withLock { answeredIds }
    }

    func readSome(into buffer: UnsafeMutableRawPointer, maxLength: Int) throws -> Int {
        condition.withLock {
            while replies.isEmpty && !isClosed {
                condition.wait()
            }
            let part = replies.prefix(maxLength)
            part.withUnsafeBytes { buffer.copyMemory(from: $0.baseAddress ?? UnsafeRawPointer(buffer), byteCount: part.count) }
            replies = Data(replies.dropFirst(part.count))
            return part.count
        }
    }

    func writeAll(_ data: Data) throws {
        let bytes = [UInt8](data)
        var start = 0
        var more = [UInt8]()
        try condition.withLock {
            while start < bytes.count {
                let head = try Frame.decodeHeader(bytes[start..<(start + Frame.headerSize)])
                let end = start + Frame.headerSize + head.payloadLength
                let payload = CBOR.decodedOp(bytes[(start + Frame.headerSize)..<end])
                start = end
                if payload.path == "late" || payload.op == "unsubscribe" {
                    idsByPath[payload.path ?? "", default: []].insert(head.id)
                    continue
                }
                answeredIds.insert(head.id)
                try Frame(type: .response, id: head.id, payload: CBOR.encode(true)).encode(into: &more)
            }
            replies.append(contentsOf: more)
            condition.signal()
        }
    }

    func close() {
        condition.withLock {
            isClosed = true
            condition.signal()
        }
    }
}

private extension CBOR {
    static func decodedOp(_ bytes: ArraySlice<UInt8>) -> (op: String, path: String?) {
        guard let value = try? decode(bytes), let request = try? TremulaRequest.fromValue(value) else {
            return ("", nil)
        }
        return (request.op, request.path)
    }
}

func assertThrows(
    _ code: String? = nil,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ action: () async throws -> Void
) async {
    do {
        try await action()
        XCTFail("Expected an error", file: file, line: line)
    } catch {
        guard let code else { return }
        let error = error as? TremulaError
        XCTAssertEqual(error?.code, code, "\(String(describing: error))", file: file, line: line)
        XCTAssertFalse(error?.detail.isEmpty ?? true, file: file, line: line)
    }
}
