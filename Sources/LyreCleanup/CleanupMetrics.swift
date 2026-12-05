import Foundation
import LyreCore

/// Measures only the portion of each phase visible after the final recognition result.
/// Waiting for a chunk can overlap that chunk's model work. A phase still in progress
/// at the deadline contributes the time spent in it up to the cutoff.
public final class CleanupMetrics: @unchecked Sendable {
    enum Phase: Hashable { case chunkWait, queueWait, prefill, decode }

    private struct Span {
        var phase: Phase
        var start: UInt64
        var end: UInt64?
    }

    private let lock = NSLock()
    private var spans: [Span] = []
    private var firstToken: UInt64?
    private var chunks = 0

    public init() {}

    func begin(_ phase: Phase, at time: UInt64 = monotonicNanos()) -> Int {
        lock.withLock {
            spans.append(Span(phase: phase, start: time))
            return spans.count - 1
        }
    }

    func end(_ span: Int?, at time: UInt64 = monotonicNanos()) {
        guard let span else { return }
        lock.withLock { spans[span].end = time }
    }

    func chunkStarted() {
        lock.withLock { chunks += 1 }
    }

    public func markFirstToken() {
        lock.withLock {
            if firstToken == nil { firstToken = monotonicNanos() }
        }
    }

    public func apply(to timing: inout DictationTimings, cutoff: UInt64? = nil) {
        let (spans, firstToken, chunks) = lock.withLock { (spans, firstToken, chunks) }
        if chunks > 0 { timing.cleanupChunks = chunks }
        guard let start = timing.stamps[.asrFinal], let done = timing.stamps[.cleanupDone] else { return }
        let end = min(done, cutoff ?? done)
        if let firstToken, (start <= firstToken && firstToken <= end) {
            timing.mark(.cleanupFirstToken, at: firstToken)
        }
        var milliseconds: [Phase: Double] = [:]
        for span in spans {
            let lower = max(start, span.start)
            let upper = min(end, span.end ?? end)
            if upper > lower { milliseconds[span.phase, default: 0] += Double(upper - lower) / 1e6 }
        }
        timing.cleanupChunkWaitMs = milliseconds[.chunkWait]
        timing.cleanupQueueWaitMs = milliseconds[.queueWait]
        timing.cleanupPrefillMs = milliseconds[.prefill]
        timing.cleanupDecodeMs = milliseconds[.decode]
    }
}
