import LyreCleanup
import LyreCore
import Testing
@testable import LyreApp

private struct CleanupGate: Sendable {
    let started: AsyncStream<Void>
    let finished: AsyncStream<Void>
    private let start: AsyncStream<Void>.Continuation
    private let finish: AsyncStream<Void>.Continuation
    private let release: AsyncStream<Void>
    private let unblock: AsyncStream<Void>.Continuation

    init() {
        (started, start) = AsyncStream.makeStream()
        (finished, finish) = AsyncStream.makeStream()
        (release, unblock) = AsyncStream.makeStream()
    }

    func wait() async {
        start.finish()
        // Simulate a GPU call that can finish even after the deadline cancels its task.
        await Task.detached {
            var iterator = release.makeAsyncIterator()
            _ = await iterator.next()
        }.value
        finish.finish()
    }

    func open() { unblock.finish() }
}

private final class TestCleaner: Cleaner, Sendable {
    let name = "ordering-test"
    let gate: CleanupGate?

    init(gate: CleanupGate? = nil) { self.gate = gate }

    func load() async throws {}

    func clean(_ request: CleanupRequest, onFirstToken: @escaping @Sendable () -> Void) async throws -> String {
        if let gate { await gate.wait() }
        onFirstToken()
        return CleanupPipeline.tidy(request.raw, style: request.style) + "."
    }
}

@MainActor
private final class InsertionRecorder {
    var queue = DictationProcessing()
    private(set) var texts: [String] = []
    private(set) var timings: [DictationTimings] = []

    func enqueue(_ raw: String, cleaner: TestCleaner) -> Task<Void, Never> {
        let pipeline = CleanupPipeline(dictionary: PersonalDictionary(entries: []), snippets: [])
        var timing = DictationTimings(recognizer: "test", cleaner: cleaner.name)
        timing.mark(.keyUp)
        return queue.enqueue { [self] previous in
            timing.mark(.asrFinal)
            let result = await DictationProcessing.cleanAndInsert(
                CleanupRequest(raw: raw), pipeline: pipeline, cleaner: cleaner, parts: [raw],
                chunker: nil, timings: timing, metrics: CleanupMetrics(), after: previous
            ) { text in
                texts.append(text)
                return .init(method: .paste, insertedAt: monotonicNanos(), ok: true)
            }
            timings.append(result.timings)
        }
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct DictationProcessingTests {
    // The filler forces model cleanup, whose result is distinguishable from the fallback.
    private let firstText = "um alpha"
    private let secondText = "um beta"

    @Test(arguments: [false, true])
    func overlappingDictationsInsertInOrder(emptyRecordingBetween: Bool) async throws {
        let recorder = InsertionRecorder()
        let slow = CleanupGate(), fast = CleanupGate()
        defer {
            slow.open()
            fast.open()
        }
        let first = recorder.enqueue(firstText, cleaner: TestCleaner(gate: slow))
        for await _ in slow.started {}
        if emptyRecordingBetween { recorder.queue.enqueue { _ in } }
        let second = recorder.enqueue(secondText, cleaner: TestCleaner(gate: fast))
        fast.open()
        for await _ in fast.finished {}
        // Give the fast result a chance to reach insertion while the slow cleanup is blocked.
        try await Task.sleep(for: .milliseconds(100))
        #expect(recorder.texts.isEmpty)

        slow.open()
        await first.value
        await second.value
        #expect(recorder.texts == ["Alpha. ", "Beta. "])
        #expect(recorder.timings.map(\.cleanupDeadlineFallback) == [false, false])
    }

    @Test func deadlineFallbackInsertsBeforeTheNextDictationAndIgnoresLateCleanup() async throws {
        let recorder = InsertionRecorder()
        let slow = CleanupGate()
        defer { slow.open() }
        let first = recorder.enqueue(firstText, cleaner: TestCleaner(gate: slow))
        for await _ in slow.started {}
        let second = recorder.enqueue(secondText, cleaner: TestCleaner())
        await first.value
        await second.value
        #expect(recorder.texts == ["Alpha ", "Beta. "])
        #expect(recorder.timings.map(\.cleanupDeadlineFallback) == [true, false])
        #expect(recorder.timings.allSatisfy { $0.stamps[.inserted] != nil })

        slow.open()
        for await _ in slow.finished {}
        try await Task.sleep(for: .milliseconds(100))
        #expect(recorder.texts == ["Alpha ", "Beta. "])
    }
}
