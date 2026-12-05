import LyreCore

public enum CleanupDeadline {
    /// Leave about 200 ms for insertion within a two-second release-to-insert target.
    public static let releaseBudgetNanos: UInt64 = 1_800_000_000

    /// The result has one consumer. Even if a cleaner can't stop immediately, it cannot
    /// delay the fallback or publish a second result.
    public static func run<Value: Sendable>(
        before deadline: UInt64, fallback: @Sendable () -> Value, cleanup: @escaping @Sendable () async -> Value
    ) async -> (result: Value, fellBack: Bool) {
        guard monotonicNanos() < deadline else { return (fallback(), true) }
        let (results, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let work = Task.detached {
            guard monotonicNanos() < deadline else {
                continuation.finish()
                return
            }
            let result = await cleanup()
            if monotonicNanos() < deadline { continuation.yield(result) }
            continuation.finish()
        }
        let timer = Task.detached {
            let now = monotonicNanos()
            if now < deadline {
                do { try await Task.sleep(for: .nanoseconds(deadline - now), clock: .suspending) }
                catch { return }
            }
            continuation.finish()
        }
        var iterator = results.makeAsyncIterator()
        let result = await iterator.next()
        work.cancel()
        timer.cancel()
        continuation.finish()
        if let result { return (result, false) }
        return (fallback(), true)
    }
}
