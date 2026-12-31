import Foundation
@testable import Tremula

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

func allocateEphemeralPort() throws -> Int {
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

/// A real server, which ends with this.
final class ServerInstance {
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
