import Foundation
@testable import Tremula

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A server that answers what a test says, and remembers what it was asked.
final class FakeServer: @unchecked Sendable {
    /// Returns nothing if there is to be no reply. An error is a map with a `code`.
    typealias Answers = @Sendable (TremulaRequest) -> TremulaValue?

    let port: Int
    private let listener: Int32
    private let answers: Answers
    private let lock = NSLock()
    private var seen: [TremulaRequest] = []
    private var accepted = 0
    private var open: [Int32] = []

    init(answers: @escaping Answers) throws {
        self.answers = answers
        (listener, port) = try TestSocket.listen()
        let thread = Thread { [self] in accept() }
        thread.start()
    }

    /// What has arrived since the last time, except for what the cluster client itself asks.
    func take() -> [TremulaRequest] {
        lock.withLock {
            defer { seen = [] }
            return seen.filter { $0.op != "cluster.topology" || $0.opts != nil }
        }
    }

    /// How many connections there have been.
    var connections: Int {
        lock.withLock { accepted }
    }

    func close() {
        TestSocket.close(listener)
        lock.withLock {
            for fd in open {
                _ = shutdown(fd, Int32(SHUT_RDWR))
            }
        }
    }

    private func accept() {
        while let fd = TestSocket.accept(listener) {
            lock.withLock {
                accepted += 1
                open.append(fd)
            }
            let thread = Thread { [self] in
                serve(fd)
                lock.withLock { open.removeAll { $0 == fd } }
                TestSocket.close(fd)
            }
            thread.start()
        }
    }

    private func serve(_ fd: Int32) {
        while let header = TestSocket.read(fd, count: Frame.headerSize),
              let head = try? Frame.decodeHeader(header[...]),
              let payload = TestSocket.read(fd, count: head.payloadLength),
              let value = try? CBOR.decode(Data(payload)),
              let request = try? TremulaRequest.fromValue(value) {
            lock.withLock { seen.append(request) }
            guard head.id != Frame.connectionId, let answer = answers(request) else { continue }
            if answer == FakeServer.hangUp { return }
            let type: FrameType = answer["code"] == nil ? .response : .error
            let reply = Frame(type: type, id: head.id, payload: CBOR.encode(answer))
            guard let bytes = try? reply.encode(), TestSocket.write(fd, bytes) else { return }
        }
    }

    static let hangUp: TremulaValue = "hang up"

    static func error(_ code: String) -> TremulaValue {
        let message: TremulaValue = "on purpose"
        return .map(["code": .string(code), "message": message])
    }

    /// Every `n`th slot belongs to the `n`th node.
    static func topology(ports: [Int]) -> TremulaValue {
        var nodes = [String: TremulaValue]()
        for port in ports {
            let node: [String: TremulaValue] = ["name": "node", "host": "127.0.0.1", "port": .int(Int64(port))]
            nodes["n\(port)"] = .map(node)
        }
        var slots = [TremulaValue]()
        for index in 0..<16 {
            let primary = "n\(ports[index % ports.count])"
            slots.append(.map(["primary": .string(primary), "in_sync": .array([])]))
        }
        var topology: [String: TremulaValue] = ["epoch": 1, "slot_count": 16, "default_depth": 1]
        topology["rules"] = .map([:])
        topology["nodes"] = .map(nodes)
        topology["slots"] = .array(slots)
        return .map(topology)
    }
}

/// Servers that say that they are a cluster, and a client that knows them.
struct FakeCluster {
    let servers: [FakeServer]
    let client: TremulaClusterClient

    var server: FakeServer { servers[0] }

    init(nodes: Int = 1, writeTimeout: Duration? = .seconds(5), answers: @escaping FakeServer.Answers) async throws {
        let ports = Box([Int]())
        servers = try (0..<nodes).map { _ in
            try FakeServer { request in
                request.op == "cluster.topology" ? FakeServer.topology(ports: ports.value) : answers(request)
            }
        }
        ports.value = servers.map(\.port)
        client = try await TremulaClusterClient.connect(
            host: "127.0.0.1", port: servers[0].port, writeTimeout: writeTimeout
        )
    }

    func close() {
        client.closeSync()
        servers.forEach { $0.close() }
    }
}

/// Something that several threads change.
final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var content: Value

    init(_ value: Value) {
        content = value
    }

    var value: Value {
        get { lock.withLock { content } }
        set { lock.withLock { content = newValue } }
    }

    /// Returns what there was before.
    func update(_ change: (Value) -> Value) -> Value {
        lock.withLock {
            defer { content = change(content) }
            return content
        }
    }
}

/// Plain sockets, the same way on all platforms.
enum TestSocket {
    static func listen() throws -> (fd: Int32, port: Int) {
        #if os(Linux)
        let kind = Int32(SOCK_STREAM.rawValue)
        #else
        let kind = SOCK_STREAM
        #endif
        let fd = socket(AF_INET, kind, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Int32 in
                guard bind(fd, pointer, length) == 0 else { return -1 }
                return getsockname(fd, pointer, &length)
            }
        }
        guard result == 0, systemListen(fd, 64) == 0 else {
            throw TremulaError.io("Failed to listen")
        }
        return (fd, Int(UInt16(bigEndian: address.sin_port)))
    }

    static func accept(_ listener: Int32) -> Int32? {
        #if canImport(Darwin)
        let fd = Darwin.accept(listener, nil, nil)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #else
        let fd = Glibc.accept(listener, nil, nil)
        #endif
        return fd < 0 ? nil : fd
    }

    static func read(_ fd: Int32, count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let part = bytes.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + done, count - done, 0) }
            guard part > 0 else { return nil }
            done += part
        }
        return bytes
    }

    static func write(_ fd: Int32, _ data: Data) -> Bool {
        #if os(Linux)
        let flags = Int32(MSG_NOSIGNAL)
        #else
        let flags: Int32 = 0
        #endif
        var done = 0
        while done < data.count {
            let part = data.withUnsafeBytes { send(fd, $0.baseAddress! + done, data.count - done, flags) }
            guard part > 0 else { return false }
            done += part
        }
        return true
    }

    static func close(_ fd: Int32) {
        #if canImport(Darwin)
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        _ = Darwin.close(fd)
        #else
        _ = Glibc.shutdown(fd, Int32(SHUT_RDWR))
        _ = Glibc.close(fd)
        #endif
    }

    private static func systemListen(_ fd: Int32, _ backlog: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.listen(fd, backlog)
        #else
        return Glibc.listen(fd, backlog)
        #endif
    }
}
