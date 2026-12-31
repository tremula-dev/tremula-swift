import Foundation

/// Errors thrown by the Tremula client, cluster client, or wire codec.
public enum TremulaError: Error, Sendable, Equatable, CustomStringConvertible {
    /// A server-returned command error with its protocol error code and detail message.
    case client(code: String, detail: String)
    /// The value at the path has the wrong type for the operation (`WRONGTYPE`).
    case wrongType(String)
    /// The path is malformed or not allowed for the operation (`INVALIDPATH`).
    case invalidPath(String)
    /// The server memory limit was reached (`OOM`).
    case outOfMemory(String)
    /// Wire framing, CBOR decoding, or protocol invariant violation.
    case protocolError(String)
    /// The request was not sent because the connection was already closed.
    case notSent(String)
    /// A transport or network I/O failure.
    case io(String)
    /// The request or connection timed out.
    case timeout

    /// Maps a server error code and message to the appropriate `TremulaError` case.
    public static func fromServer(code: String, message: String) -> TremulaError {
        switch code {
        case "WRONGTYPE":
            return .wrongType(message)
        case "INVALIDPATH":
            return .invalidPath(message)
        case "OOM":
            return .outOfMemory(message)
        default:
            return .client(code: code, detail: message)
        }
    }

    /// The server error code if this error originated from an Error frame.
    public var code: String? {
        switch self {
        case .client(let code, _):
            return code
        case .wrongType:
            return "WRONGTYPE"
        case .invalidPath:
            return "INVALIDPATH"
        case .outOfMemory:
            return "OOM"
        case .protocolError, .notSent, .io, .timeout:
            return nil
        }
    }

    /// Human-readable error message.
    public var detail: String {
        switch self {
        case .client(_, let detail):
            return detail
        case .wrongType(let detail):
            return detail
        case .invalidPath(let detail):
            return detail
        case .outOfMemory(let detail):
            return detail
        case .protocolError(let detail):
            return detail
        case .notSent(let detail):
            return detail
        case .io(let detail):
            return detail
        case .timeout:
            return "Operation timed out"
        }
    }

    /// Whether a cluster client may retry a request that failed with this error.
    public var isRetryable: Bool {
        switch self {
        case .io, .notSent, .timeout:
            return true
        case .client(let code, _):
            return code == "TRYAGAIN"
        case .wrongType, .invalidPath, .outOfMemory, .protocolError:
            return false
        }
    }

    /// The same, except that it doesn't claim that nothing was sent if something may have been.
    func unlessSent(_ maybeSent: Bool) -> TremulaError {
        if maybeSent, case .notSent(let reason) = self {
            return .io(reason)
        }
        return self
    }

    public var description: String {
        if let code {
            return "\(code): \(detail)"
        }
        switch self {
        case .protocolError(let msg):
            return "ProtocolError: \(msg)"
        case .notSent(let msg):
            return "NotSentError: \(msg)"
        case .io(let msg):
            return "IOError: \(msg)"
        case .timeout:
            return "TimeoutError: Operation timed out"
        default:
            return detail
        }
    }
}
