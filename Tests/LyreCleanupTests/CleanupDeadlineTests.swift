import LyreCore
import Testing
@testable import LyreCleanup

private actor DeadlineCleaner: Cleaner {
    nonisolated let name = "deadline-test"
    let delay: Duration
    private(set) var started = false
    private(set) var finished = false

    init(delay: Duration = .zero) { self.delay = delay }

    func load() async throws {}

    func clean(_ req: CleanupRequest, onFirstToken: @escaping @Sendable () -> Void) async throws -> String {
        started = true
        if delay > .zero {
            // Model execution can outlive cancellation while waiting for the GPU.
            let delay = self.delay
            await Task.detached { try? await Task.sleep(for: delay) }.value
        }
        onFirstToken()
        finished = true
        return CleanupPipeline.tidy(req.raw, style: req.style) + "."
    }
}

@Suite struct CleanupDeadlineTests {
    let pipeline = CleanupPipeline(dictionary: PersonalDictionary(entries: []), snippets: [])
    let request = CleanupRequest(raw: String(repeating: "x ", count: 12))

    @Test func fastCleanerWins() async {
        let cleaner = DeadlineCleaner()
        let selection = await CleanupDeadline.run(before: monotonicNanos() + 2_000_000_000,
                                                  fallback: { pipeline.deterministic(request) }) {
            (try? await pipeline.run(request, cleaner: cleaner) {}) ?? pipeline.deterministic(request)
        }
        #expect(!selection.fellBack)
        #expect(selection.result.usedModel)
        #expect(selection.result.text == pipeline.deterministic(request).text + ".")
    }

    @Test func slowCleanerProducesOneInsertionBeforeTheModelFinishes() async throws {
        let cleaner = DeadlineCleaner(delay: .milliseconds(600))
        let deterministic = try await pipeline.run(request, cleaner: PassthroughCleaner()) {}
        let (lateResults, late) = AsyncStream<CleanupPipeline.Result>.makeStream()
        let selection = await CleanupDeadline.run(before: monotonicNanos() + 150_000_000,
                                                  fallback: { pipeline.deterministic(request) }) {
            defer { late.finish() }
            let result = (try? await pipeline.run(request, cleaner: cleaner) {}) ?? pipeline.deterministic(request)
            late.yield(result)
            return result
        }
        #expect(selection.fellBack)
        #expect(!selection.result.usedModel)
        #expect(await cleaner.started)
        #expect(await !cleaner.finished)

        // The insertion path consumes the same single result the controller does.
        var insertions: [String] = []
        insertions.append(selection.result.text)
        if await cleaner.started {
            var completions = lateResults.makeAsyncIterator()
            let lateResult = try #require(await completions.next())
            #expect(lateResult.usedModel)
            #expect(lateResult.text != selection.result.text)
        }
        #expect(insertions == [deterministic.text])
    }

    @Test func elapsedReleaseBudgetNeverStartsCleanup() async {
        let cleaner = DeadlineCleaner()
        let selection = await CleanupDeadline.run(before: monotonicNanos(),
                                                  fallback: { pipeline.deterministic(request) }) {
            (try? await pipeline.run(request, cleaner: cleaner) {}) ?? pipeline.deterministic(request)
        }
        #expect(selection.fellBack)
        #expect(await !cleaner.started)
    }

    @Test func deadlineRowClipsAnInProgressPrefill() {
        let ms: UInt64 = 1_000_000
        let metrics = CleanupMetrics()
        let queue = metrics.begin(.queueWait, at: 10 * ms)
        metrics.end(queue, at: 25 * ms)
        let wait = metrics.begin(.chunkWait, at: 20 * ms)
        let prefill = metrics.begin(.prefill, at: 25 * ms)
        var timing = DictationTimings(recognizer: "test", cleaner: "test")
        timing.mark(.asrFinal, at: 20 * ms)
        timing.mark(.cleanupDone, at: 55 * ms)
        timing.cleanupDeadlineFallback = true
        metrics.apply(to: &timing, cutoff: 50 * ms)
        metrics.end(prefill, at: 100 * ms)
        metrics.end(wait, at: 100 * ms)
        let row = TimingRecord(timing)
        #expect(row.cleanupDeadlineFallback == true)
        #expect(row.cleanupChunkWaitMs == 30)
        #expect(row.cleanupQueueWaitMs == 5)
        #expect(row.cleanupPrefillMs == 25)
        #expect(row.cleanupDecodeMs == nil)
    }
}
