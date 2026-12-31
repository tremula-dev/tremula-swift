import Foundation

/// A live push subscription opened by `TremulaClient.watch`, `streamFollow`, or `liveQuery`.
///
/// Conforms to `AsyncSequence` so events can be consumed with `for await event in sub`,
/// or pulled individually via `await sub.next()` / `await sub.next(timeout:)`.
public final class TremulaSubscription: AsyncSequence, @unchecked Sendable {
    public typealias Element = TremulaValue

    public struct AsyncIterator: AsyncIteratorProtocol {
        private let subscription: TremulaSubscription

        init(subscription: TremulaSubscription) {
            self.subscription = subscription
        }

        public mutating func next() async -> TremulaValue? {
            await subscription.next()
        }
    }

    public let id: UInt16
    public let path: String

    private let lock = NSLock()
    private let capacity: Int
    private var _ack: TremulaValue = .null
    private var _isClosed: Bool = false
    private var _isLagged: Bool = false
    private var buffer: [TremulaValue] = []
    private var head: Int = 0
    private var nextWaiterToken: UInt64 = 0
    private var waiters: [(token: UInt64, continuation: CheckedContinuation<TremulaValue?, Never>)] = []

    init(id: UInt16, path: String, capacity: Int = 64) {
        self.id = id
        self.path = path
        self.capacity = Swift.max(1, capacity)
    }

    /// The acknowledgment payload returned by the server when the subscription was opened.
    public var ack: TremulaValue {
        lock.lock()
        defer { lock.unlock() }
        return _ack
    }

    /// Whether the subscription has ended (either by `unsubscribe`, `END_OF_STREAM`, disconnect, or lag).
    public var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isClosed
    }

    /// Whether the client fell behind and dropped events, causing the subscription to close.
    public var isLagged: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isLagged
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(subscription: self)
    }

    /// Waits for the next push event, or returns `nil` once the subscription closes and all buffered events are drained.
    public func next() async -> TremulaValue? {
        if let immediate = tryPopImmediate() {
            return immediate
        }

        let token = allocateToken()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resolved = registerWaiter(token: token, continuation: continuation)
                if let resolved {
                    continuation.resume(returning: resolved)
                }
            }
        } onCancel: {
            self.cancelWaiter(token: token)
        }
    }

    /// Waits for the next push event up to `timeout`.
    /// Returns `nil` if the timeout elapses or if the subscription closes.
    public func next(timeout: Duration) async -> TremulaValue? {
        if let immediate = tryPopImmediate() {
            return immediate
        }

        let token = allocateToken()
        let timeoutTask = Task {
            try? await Task.sleep(for: timeout)
            self.cancelWaiter(token: token)
        }
        defer { timeoutTask.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resolved = registerWaiter(token: token, continuation: continuation)
                if let resolved {
                    continuation.resume(returning: resolved)
                }
            }
        } onCancel: {
            timeoutTask.cancel()
            self.cancelWaiter(token: token)
        }
    }

    // MARK: - Internal Delivery

    func acknowledge(_ value: TremulaValue) {
        lock.lock()
        _ack = value
        lock.unlock()
    }

    /// Delivers a push event without blocking. Returns `false` if the buffer was full,
    /// marking the subscription as lagged and closed.
    func deliver(_ event: TremulaValue) -> Bool {
        lock.lock()
        if _isClosed {
            lock.unlock()
            return true
        }
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            lock.unlock()
            waiter.continuation.resume(returning: event)
            return true
        }
        let bufferedCount = buffer.count - head
        if bufferedCount >= capacity {
            _isLagged = true
            _isClosed = true
            let pending = waiters
            waiters.removeAll()
            lock.unlock()
            for w in pending {
                w.continuation.resume(returning: nil)
            }
            return false
        }
        buffer.append(event)
        lock.unlock()
        return true
    }

    /// Closes the subscription. Already buffered events remain readable until drained.
    func finish() {
        lock.lock()
        if _isClosed {
            lock.unlock()
            return
        }
        _isClosed = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for w in pending {
            w.continuation.resume(returning: nil)
        }
    }

    // MARK: - Private Queue Helpers

    /// Returns `.some(event)` if an event was buffered, `.some(nil)` if closed & drained,
    /// or `nil` if the caller must suspend.
    private func tryPopImmediate() -> TremulaValue?? {
        lock.lock()
        defer { lock.unlock() }
        if head < buffer.count {
            let value = buffer[head]
            head += 1
            compactIfNeeded()
            return .some(value)
        }
        if _isClosed {
            return .some(nil)
        }
        return .none
    }

    private func allocateToken() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        nextWaiterToken &+= 1
        return nextWaiterToken
    }

    private func registerWaiter(
        token: UInt64,
        continuation: CheckedContinuation<TremulaValue?, Never>
    ) -> TremulaValue?? {
        lock.lock()
        defer { lock.unlock() }
        if head < buffer.count {
            let value = buffer[head]
            head += 1
            compactIfNeeded()
            return .some(value)
        }
        if _isClosed {
            return .some(nil)
        }
        waiters.append((token, continuation))
        return .none
    }

    private func cancelWaiter(token: UInt64) {
        lock.lock()
        guard let idx = waiters.firstIndex(where: { $0.token == token }) else {
            lock.unlock()
            return
        }
        let waiter = waiters.remove(at: idx)
        lock.unlock()
        waiter.continuation.resume(returning: nil)
    }

    private func compactIfNeeded() {
        if head >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 32 && head * 2 >= buffer.count {
            buffer.removeFirst(head)
            head = 0
        }
    }
}
