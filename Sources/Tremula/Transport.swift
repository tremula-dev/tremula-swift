import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(Network)
import Network
import Security
#endif

/// TLS configuration for Tremula client connections.
public struct TLSConfiguration: Sendable, Equatable, ExpressibleByBooleanLiteral {
    /// Whether TLS is enabled.
    public var enabled: Bool
    /// Optional SNI server name (defaults to the connection host if `nil`).
    public var serverName: String?
    /// Optional PEM- or DER-encoded CA certificate to trust in addition to / instead of system roots.
    public var caCertificate: Data?
    /// Skip certificate verification (for local development/testing only).
    public var allowInsecure: Bool

    public init(
        enabled: Bool = true,
        serverName: String? = nil,
        caCertificate: Data? = nil,
        allowInsecure: Bool = false
    ) {
        self.enabled = enabled
        self.serverName = serverName
        self.caCertificate = caCertificate
        self.allowInsecure = allowInsecure
    }

    public init(booleanLiteral value: Bool) {
        self.init(enabled: value)
    }

    public static let disabled = TLSConfiguration(enabled: false)
    public static let `default` = TLSConfiguration(enabled: true)
}

protocol TremulaTransport: Sendable {
    func readSome(into buffer: UnsafeMutableRawPointer, maxLength: Int) throws -> Int
    func writeAll(_ data: Data) throws
    func close()
}

// MARK: - Buffered Frame Reader

final class BufferedFrameReader {
    private let transport: TremulaTransport
    private var buffer: [UInt8]
    private var head: Int = 0
    private var tail: Int = 0

    init(transport: TremulaTransport, bufferSize: Int = 65_536) {
        self.transport = transport
        self.buffer = [UInt8](repeating: 0, count: bufferSize)
    }

    func readFrame() throws -> Frame {
        var header = [UInt8](repeating: 0, count: Frame.headerSize)
        try readExact(into: &header, count: Frame.headerSize)
        let (type, flags, id, payloadLength) = try Frame.decodeHeader(header[...])

        if payloadLength == 0 {
            return Frame(type: type, flags: flags, id: id, payload: Data())
        }

        var payload = [UInt8](repeating: 0, count: payloadLength)
        try readExact(into: &payload, count: payloadLength)
        return Frame(type: type, flags: flags, id: id, payload: Data(payload))
    }

    private func readExact(into dest: inout [UInt8], count: Int) throws {
        var written = 0
        while written < count {
            let available = tail - head
            if available > 0 {
                let take = min(available, count - written)
                dest.withUnsafeMutableBytes { dstPtr in
                    buffer.withUnsafeBytes { srcPtr in
                        guard let dstBase = dstPtr.baseAddress, let srcBase = srcPtr.baseAddress else { return }
                        memcpy(dstBase + written, srcBase + head, take)
                    }
                }
                head += take
                written += take
                if head == tail {
                    head = 0
                    tail = 0
                }
                continue
            }

            // If remaining request is large, read directly into destination buffer.
            let remaining = count - written
            if remaining >= buffer.count {
                let n = try dest.withUnsafeMutableBytes { dstPtr -> Int in
                    guard let base = dstPtr.baseAddress else { return 0 }
                    return try transport.readSome(into: base + written, maxLength: remaining)
                }
                if n == 0 {
                    throw TremulaError.io("Connection closed by peer (EOF)")
                }
                written += n
            } else {
                head = 0
                tail = 0
                let n = try buffer.withUnsafeMutableBytes { bufPtr -> Int in
                    guard let base = bufPtr.baseAddress else { return 0 }
                    return try transport.readSome(into: base, maxLength: bufPtr.count)
                }
                if n == 0 {
                    throw TremulaError.io("Connection closed by peer (EOF)")
                }
                tail = n
            }
        }
    }
}

// MARK: - Cross-Platform POSIX Socket Transport (TCP & Unix Domain Sockets)

final class POSIXTransport: TremulaTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    private var isClosed: Bool = false
    private var activeOps: Int = 0

    private init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        close()
    }

    static func connectTCP(host: String, port: Int, timeout: Duration?) throws -> POSIXTransport {
        #if os(Linux)
        let sockStream = Int32(SOCK_STREAM.rawValue)
        #else
        let sockStream = SOCK_STREAM
        #endif

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = sockStream
        hints.ai_protocol = Int32(IPPROTO_TCP)

        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &res)
        guard status == 0, let addrList = res else {
            let msg = String(cString: gai_strerror(status))
            throw TremulaError.io("Failed to resolve \(host):\(port): \(msg)")
        }
        defer { freeaddrinfo(addrList) }

        let timeoutMs: Int32
        if let timeout {
            let comps = timeout.components
            let ms = comps.seconds * 1000 + comps.attoseconds / 1_000_000_000_000_000
            timeoutMs = Int32(clamping: max(1, ms))
        } else {
            timeoutMs = -1
        }

        var lastError: String = "Unable to connect to \(host):\(port)"
        var cursor: UnsafeMutablePointer<addrinfo>? = addrList
        while let info = cursor {
            cursor = info.pointee.ai_next
            let sock = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if sock < 0 {
                lastError = posixErrorMessage(errno)
                continue
            }

            if connectSocket(sock, addr: info.pointee.ai_addr, addrLen: info.pointee.ai_addrlen, timeoutMs: timeoutMs, errorOut: &lastError) {
                var one: Int32 = 1
                _ = setsockopt(sock, Int32(IPPROTO_TCP), TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
                #if canImport(Darwin)
                _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                #endif
                return POSIXTransport(fd: sock)
            } else {
                _ = systemClose(sock)
            }
        }

        throw TremulaError.io("Connect failed for \(host):\(port): \(lastError)")
    }

    static func connectUnix(path: String) throws -> POSIXTransport {
        #if os(Linux)
        let sockStream = Int32(SOCK_STREAM.rawValue)
        #else
        let sockStream = SOCK_STREAM
        #endif

        let sock = socket(AF_UNIX, sockStream, 0)
        guard sock >= 0 else {
            throw TremulaError.io("Failed to create Unix socket: \(posixErrorMessage(errno))")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            _ = systemClose(sock)
            throw TremulaError.io("Unix socket path too long: \(path)")
        }

        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for i in 0..<pathBytes.count {
                buf[i] = pathBytes[i]
            }
            buf[pathBytes.count] = 0
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                systemConnect(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            let msg = posixErrorMessage(errno)
            _ = systemClose(sock)
            throw TremulaError.io("Failed to connect to Unix socket \(path): \(msg)")
        }

        #if canImport(Darwin)
        var one: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        return POSIXTransport(fd: sock)
    }

    private static func connectSocket(
        _ sock: Int32,
        addr: UnsafePointer<sockaddr>,
        addrLen: socklen_t,
        timeoutMs: Int32,
        errorOut: inout String
    ) -> Bool {
        if timeoutMs < 0 {
            if systemConnect(sock, addr, addrLen) == 0 {
                return true
            }
            errorOut = posixErrorMessage(errno)
            return false
        }

        let origFlags = fcntl(sock, F_GETFL, 0)
        if origFlags >= 0 {
            _ = fcntl(sock, F_SETFL, origFlags | O_NONBLOCK)
        }
        defer {
            if origFlags >= 0 {
                _ = fcntl(sock, F_SETFL, origFlags)
            }
        }

        if systemConnect(sock, addr, addrLen) == 0 {
            return true
        }
        let err = errno
        if err != EINPROGRESS {
            errorOut = posixErrorMessage(err)
            return false
        }

        var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
        let pollResult = poll(&pfd, 1, timeoutMs)
        if pollResult == 0 {
            errorOut = "Connection timed out"
            return false
        }
        if pollResult < 0 {
            errorOut = posixErrorMessage(errno)
            return false
        }

        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len) != 0 {
            errorOut = posixErrorMessage(errno)
            return false
        }
        if soError != 0 {
            errorOut = posixErrorMessage(soError)
            return false
        }
        return true
    }

    func readSome(into buffer: UnsafeMutableRawPointer, maxLength: Int) throws -> Int {
        let currentFd = try retainFd()
        defer { releaseFd() }

        while true {
            let n = POSIXTransport.systemRecv(currentFd, buffer, maxLength, 0)
            if n >= 0 {
                return n
            }
            let err = errno
            if err == EINTR {
                continue
            }
            throw TremulaError.io("Socket read failed: \(POSIXTransport.posixErrorMessage(err))")
        }
    }

    func writeAll(_ data: Data) throws {
        if data.isEmpty { return }
        let currentFd = try retainFd()
        defer { releaseFd() }

        #if os(Linux)
        let sendFlags = Int32(MSG_NOSIGNAL)
        #else
        let sendFlags: Int32 = 0
        #endif

        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalSent = 0
            while totalSent < rawBuf.count {
                let n = POSIXTransport.systemSend(currentFd, base + totalSent, rawBuf.count - totalSent, sendFlags)
                if n > 0 {
                    totalSent += n
                } else if n == 0 {
                    throw TremulaError.io("Socket closed during write")
                } else {
                    let err = errno
                    if err == EINTR { continue }
                    throw TremulaError.io("Socket write failed: \(POSIXTransport.posixErrorMessage(err))")
                }
            }
        }
    }

    func close() {
        lock.lock()
        if isClosed {
            lock.unlock()
            return
        }
        isClosed = true
        let currentFd = fd
        let shouldCloseNow = (activeOps == 0)
        if shouldCloseNow {
            fd = -1
        }
        lock.unlock()

        if currentFd >= 0 {
            #if os(Linux)
            _ = shutdown(currentFd, Int32(SHUT_RDWR))
            #else
            _ = shutdown(currentFd, SHUT_RDWR)
            #endif
            if shouldCloseNow {
                _ = POSIXTransport.systemClose(currentFd)
            }
        }
    }

    private func retainFd() throws -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        if isClosed || fd < 0 {
            throw TremulaError.io("Connection closed")
        }
        activeOps += 1
        return fd
    }

    private func releaseFd() {
        lock.lock()
        activeOps -= 1
        let toClose: Int32
        if isClosed && activeOps == 0 && fd >= 0 {
            toClose = fd
            fd = -1
        } else {
            toClose = -1
        }
        lock.unlock()

        if toClose >= 0 {
            _ = POSIXTransport.systemClose(toClose)
        }
    }

    private static func posixErrorMessage(_ err: Int32) -> String {
        if let cstr = strerror(err) {
            return String(cString: cstr)
        }
        return "errno \(err)"
    }

    private static func systemConnect(_ fd: Int32, _ addr: UnsafePointer<sockaddr>, _ len: socklen_t) -> Int32 {
        #if canImport(Darwin)
        return Darwin.connect(fd, addr, len)
        #elseif canImport(Glibc)
        return Glibc.connect(fd, addr, len)
        #elseif canImport(Musl)
        return Musl.connect(fd, addr, len)
        #endif
    }

    private static func systemClose(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.close(fd)
        #elseif canImport(Glibc)
        return Glibc.close(fd)
        #elseif canImport(Musl)
        return Musl.close(fd)
        #endif
    }

    private static func systemRecv(_ fd: Int32, _ buf: UnsafeMutableRawPointer, _ len: Int, _ flags: Int32) -> Int {
        #if canImport(Darwin)
        return Darwin.recv(fd, buf, len, flags)
        #elseif canImport(Glibc)
        return Glibc.recv(fd, buf, len, flags)
        #elseif canImport(Musl)
        return Musl.recv(fd, buf, len, flags)
        #endif
    }

    private static func systemSend(_ fd: Int32, _ buf: UnsafeRawPointer, _ len: Int, _ flags: Int32) -> Int {
        #if canImport(Darwin)
        return Darwin.send(fd, buf, len, flags)
        #elseif canImport(Glibc)
        return Glibc.send(fd, buf, len, flags)
        #elseif canImport(Musl)
        return Musl.send(fd, buf, len, flags)
        #endif
    }
}

// MARK: - Apple Network.framework TLS Transport

#if canImport(Network)
final class NetworkTLSTransport: TremulaTransport, @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var isClosed: Bool = false

    private init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    deinit {
        close()
    }

    static func connect(host: String, port: Int, tls: TLSConfiguration, timeout: Duration?) throws -> NetworkTLSTransport {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw TremulaError.io("Invalid port: \(port)")
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true

        let tlsOptions = NWProtocolTLS.Options()
        let secOptions = tlsOptions.securityProtocolOptions
        let sni = tls.serverName ?? host
        sni.withCString { cstr in
            sec_protocol_options_set_tls_server_name(secOptions, cstr)
        }

        if tls.allowInsecure {
            sec_protocol_options_set_verify_block(
                secOptions,
                { _, _, complete in
                    complete(true)
                },
                DispatchQueue.global(qos: .userInitiated)
            )
        } else if let caData = tls.caCertificate {
            let derCerts = extractDERCertificates(from: caData)
            let secCerts = derCerts.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            guard !secCerts.isEmpty else {
                throw TremulaError.io("Invalid CA certificate data")
            }
            sec_protocol_options_set_verify_block(
                secOptions,
                { _, trust, complete in
                    let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
                    SecTrustSetAnchorCertificates(secTrust, secCerts as CFArray)
                    SecTrustSetAnchorCertificatesOnly(secTrust, true)
                    var cfError: CFError?
                    let ok = SecTrustEvaluateWithError(secTrust, &cfError)
                    complete(ok)
                },
                DispatchQueue.global(qos: .userInitiated)
            )
        }

        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        let connection = NWConnection(to: endpoint, using: params)
        let queue = DispatchQueue(label: "tremula.nw.tls.\(host):\(port)")

        final class ConnectState: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            var error: Error?
            let semaphore = DispatchSemaphore(value: 0)

            func complete(error: Error?) {
                lock.lock()
                if finished {
                    lock.unlock()
                    return
                }
                finished = true
                self.error = error
                lock.unlock()
                semaphore.signal()
            }
        }

        let state = ConnectState()
        connection.stateUpdateHandler = { newState in
            switch newState {
            case .ready:
                state.complete(error: nil)
            case .failed(let err):
                state.complete(error: TremulaError.io("TLS connection failed: \(err)"))
            case .waiting(let err):
                state.complete(error: TremulaError.io("TLS connection waiting/refused: \(err)"))
            case .cancelled:
                state.complete(error: TremulaError.io("TLS connection cancelled"))
            default:
                break
            }
        }
        connection.start(queue: queue)

        let waitResult: DispatchTimeoutResult
        if let timeout {
            let comps = timeout.components
            let nanos = comps.seconds * 1_000_000_000 + comps.attoseconds / 1_000_000_000
            waitResult = state.semaphore.wait(timeout: .now() + .nanoseconds(Int(clamping: max(1, nanos))))
        } else {
            state.semaphore.wait()
            waitResult = .success
        }

        connection.stateUpdateHandler = nil

        if waitResult == .timedOut {
            connection.cancel()
            throw TremulaError.timeout
        }
        if let error = state.error {
            connection.cancel()
            throw error
        }

        return NetworkTLSTransport(connection: connection, queue: queue)
    }

    func readSome(into buffer: UnsafeMutableRawPointer, maxLength: Int) throws -> Int {
        lock.lock()
        if isClosed {
            lock.unlock()
            throw TremulaError.io("Connection closed")
        }
        lock.unlock()

        final class ReadResult: @unchecked Sendable {
            var data: Data?
            var isComplete = false
            var error: NWError?
            let semaphore = DispatchSemaphore(value: 0)
        }

        let result = ReadResult()
        connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { content, _, isComplete, error in
            result.data = content
            result.isComplete = isComplete
            result.error = error
            result.semaphore.signal()
        }
        result.semaphore.wait()

        if let error = result.error {
            throw TremulaError.io("TLS read failed: \(error)")
        }
        guard let data = result.data, !data.isEmpty else {
            return 0
        }
        data.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), count: data.count)
        return data.count
    }

    func writeAll(_ data: Data) throws {
        lock.lock()
        if isClosed {
            lock.unlock()
            throw TremulaError.io("Connection closed")
        }
        lock.unlock()

        final class WriteResult: @unchecked Sendable {
            var error: NWError?
            let semaphore = DispatchSemaphore(value: 0)
        }

        let result = WriteResult()
        connection.send(content: data, completion: .contentProcessed { error in
            result.error = error
            result.semaphore.signal()
        })
        result.semaphore.wait()

        if let error = result.error {
            throw TremulaError.io("TLS write failed: \(error)")
        }
    }

    func close() {
        lock.lock()
        if isClosed {
            lock.unlock()
            return
        }
        isClosed = true
        lock.unlock()
        connection.cancel()
    }

    private static func extractDERCertificates(from data: Data) -> [Data] {
        guard let text = String(data: data, encoding: .utf8),
              text.contains("-----BEGIN CERTIFICATE-----")
        else {
            return [data]
        }
        var results = [Data]()
        let blocks = text.components(separatedBy: "-----BEGIN CERTIFICATE-----")
        for block in blocks.dropFirst() {
            guard let endRange = block.range(of: "-----END CERTIFICATE-----") else { continue }
            let base64 = block[..<endRange.lowerBound]
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
                .trimmingCharacters(in: .whitespaces)
            if let der = Data(base64Encoded: base64) {
                results.append(der)
            }
        }
        return results
    }
}
#endif

// MARK: - Transport Factory

enum TransportFactory {
    static func connect(host: String, port: Int, tls: TLSConfiguration, timeout: Duration?) throws -> TremulaTransport {
        if tls.enabled {
            #if canImport(Network)
            return try NetworkTLSTransport.connect(host: host, port: port, tls: tls, timeout: timeout)
            #else
            throw TremulaError.io("TLS requires Network.framework on Apple platforms")
            #endif
        }
        return try POSIXTransport.connectTCP(host: host, port: port, timeout: timeout)
    }

    static func connectUnix(path: String) throws -> TremulaTransport {
        try POSIXTransport.connectUnix(path: path)
    }
}
