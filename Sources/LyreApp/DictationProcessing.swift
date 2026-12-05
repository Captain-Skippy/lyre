import LyreCleanup
import LyreCore

@MainActor
struct DictationProcessing {
    private var lastProcessing: Task<Void, Never>?

    /// Recognition and cleanup can overlap, but insertion waits for the previous task.
    @discardableResult
    mutating func enqueue(_ process: @escaping @MainActor (Task<Void, Never>?) async -> Void) -> Task<Void, Never> {
        let previous = lastProcessing
        let current = Task {
            await process(previous)
            // An empty or failed recording must still keep later insertions behind earlier ones.
            await previous?.value
        }
        lastProcessing = current
        return current
    }

    static func cleanAndInsert(
        _ request: CleanupRequest, pipeline: CleanupPipeline, cleaner: any Cleaner,
        parts: [String], chunker: ChunkedCleanup?, timings: DictationTimings, metrics: CleanupMetrics,
        after previous: Task<Void, Never>?, insert: @MainActor (String) async -> Inserter.Outcome
    ) async -> (text: String, timings: DictationTimings, outcome: Inserter.Outcome) {
        var t = timings
        let clean: @Sendable () async -> CleanupPipeline.Result = {
            if let chunker, case .dictation = request.mode {
                return await chunker.finish(parts: parts) { metrics.markFirstToken() }
            }
            do {
                return try await pipeline.run(request, cleaner: cleaner, metrics: metrics) { metrics.markFirstToken() }
            } catch {
                return .init(text: CleanupPipeline.tidy(request.raw, style: request.style), usedModel: false, fellBack: "\(error)")
            }
        }
        let deadline = request.mode == .dictation && !(cleaner is PassthroughCleaner)
            ? t.stamps[.keyUp].map { $0 + CleanupDeadline.releaseBudgetNanos } : nil
        let result: CleanupPipeline.Result
        if let deadline {
            let decision = await CleanupDeadline.run(before: deadline,
                                                     fallback: { pipeline.deterministic(request) }, cleanup: clean)
            result = decision.result
            t.cleanupDeadlineFallback = decision.fellBack
            if decision.fellBack, let chunker { Task { await chunker.cancel() } }
        } else {
            result = await clean()
            if case .dictation = request.mode { t.cleanupDeadlineFallback = false }
        }
        t.mark(.cleanupDone)
        metrics.apply(to: &t, cutoff: t.cleanupDeadlineFallback == true ? deadline : nil)
        if !result.usedModel { t.note = "fast path" }
        if result.fellBack != nil { t.note = result.usedModel ? "fell back: hard check" : "fell back: cleanup error" }
        if t.cleanupDeadlineFallback == true { t.note = "cleanup deadline" }

        var text = result.text
        // Leave a trailing space so the next dictation continues the sentence.
        if case .dictation = request.mode, request.style != .terminal, !text.hasSuffix("\n") { text += " " }
        await previous?.value
        let outcome = await insert(text)
        if let at = outcome.insertedAt { t.mark(.inserted, at: at) }
        return (text, t, outcome)
    }
}
