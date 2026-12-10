import Foundation
import Testing
@testable import LyreASR

/// Thread-safe counters for verifying cooperative cancellation and actor serialization.
private final class DecodeProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var _active = 0
    private var _maxActive = 0
    private var _stepsPerCall: [Int] = []
    private var _cancelledCalls = 0
    private var _completedCalls = 0

    func enterCall() -> Int {
        lock.withLock {
            _active += 1
            _maxActive = max(_maxActive, _active)
            _stepsPerCall.append(0)
            return _stepsPerCall.count - 1
        }
    }

    func recordStep(callIndex: Int) {
        lock.withLock {
            _stepsPerCall[callIndex] += 1
        }
    }

    func leaveCall(cancelled: Bool) {
        lock.withLock {
            _active -= 1
            if cancelled { _cancelledCalls += 1 } else { _completedCalls += 1 }
        }
    }

    var maxActive: Int { lock.withLock { _maxActive } }
    var stepsPerCall: [Int] { lock.withLock { _stepsPerCall } }
    var cancelledCalls: Int { lock.withLock { _cancelledCalls } }
    var completedCalls: Int { lock.withLock { _completedCalls } }
}

@Suite struct QwenRecognizerTests {
    @Test func decodeTokensStopsOnEOSCapAndRepetition() throws {
        // Stops cleanly at EOS token.
        let eosSeq = [10, 20, 30, 151645, 40]
        var idx = 0
        let out = try Qwen3ASRRecognizer.decodeTokens(
            maxTokens: 100,
            firstToken: { idx = 1; return eosSeq[0] },
            nextToken: { _ in defer { idx += 1 }; return eosSeq[idx] }
        )
        #expect(out == [10, 20, 30])

        // Respects maxTokens == 0 and small caps.
        #expect(try Qwen3ASRRecognizer.decodeTokens(maxTokens: 0, firstToken: { 1 }, nextToken: { $0 + 1 }) == [])
        let capped = try Qwen3ASRRecognizer.decodeTokens(maxTokens: 4, firstToken: { 1 }, nextToken: { $0 + 1 })
        #expect(capped == [1, 2, 3, 4])

        // Triggers repetition backstop at 24 tokens when <= 3 distinct IDs repeat.
        var repStep = 0
        let repeated = try Qwen3ASRRecognizer.decodeTokens(
            maxTokens: 200,
            firstToken: { 7 },
            nextToken: { _ in repStep += 1; return [7, 8, 9][repStep % 3] }
        )
        #expect(repeated.count == 24)

        // Periodic cleanup fires at tokenIndex == 256.
        var cleanups = 0
        let longOut = try Qwen3ASRRecognizer.decodeTokens(
            maxTokens: 260,
            firstToken: { 1 },
            nextToken: { $0 + 1 },
            onPeriodicCleanup: { cleanups += 1 }
        )
        #expect(longOut.count == 260)
        #expect(cleanups == 1)
    }

    @Test func decodeTokensThrowsPromptlyOnCancellation() {
        var steps = 0
        var cancelled = false
        #expect(throws: CancellationError.self) {
            _ = try Qwen3ASRRecognizer.decodeTokens(
                maxTokens: 100,
                isCancelled: { cancelled },
                firstToken: { steps += 1; return 1 },
                nextToken: { prev in
                    steps += 1
                    if steps == 3 { cancelled = true }
                    return prev + 1
                }
            )
        }
        #expect(steps == 3)
    }

    @Test func votingEarlyExitCancelsQwenDecodeAndNextUtteranceSucceeds() async throws {
        let probe = DecodeProbe()
        let qwen = Qwen3ASRRecognizer { samples, _, maxTokens in
            let callIndex = probe.enterCall()
            let wantSteps = samples.isEmpty ? 120 : 4
            var cancelled = false
            defer { probe.leaveCall(cancelled: cancelled) }
            do {
                let tokens = try Qwen3ASRRecognizer.decodeTokens(
                    maxTokens: min(maxTokens, wantSteps),
                    firstToken: {
                        probe.recordStep(callIndex: callIndex)
                        Thread.sleep(forTimeInterval: 0.01)
                        return 1
                    },
                    nextToken: { prev in
                        probe.recordStep(callIndex: callIndex)
                        Thread.sleep(forTimeInterval: 0.01)
                        return prev + 1
                    }
                )
                return tokens.count == 4 ? "The hat sat." : "abandoned"
            } catch is CancellationError {
                cancelled = true
                throw CancellationError()
            }
        }

        // Utterance 1: primary and v2 agree -> early exit cancels Qwen mid-decode.
        let agreeingVote = VotingRecognizer(
            [StubRecognizer("p", "The cat sat.", delay: .milliseconds(25)),
             qwen,
             StubRecognizer("v2", "the cat sat", delay: .milliseconds(25))],
            grace: .seconds(2)
        )
        let t0 = ContinuousClock.now
        let first = try await agreeingVote.transcribe([])
        let elapsed = ContinuousClock.now - t0
        #expect(first == "The cat sat.")
        #expect(elapsed < .milliseconds(500))

        // Utterance 2 immediately follows on the same Qwen instance (non-empty samples -> 4 steps),
        // where primary and v2 disagree so Qwen's full output is needed to break the tie.
        let disagreeingVote = VotingRecognizer(
            [StubRecognizer("p", "The cat sat."),
             qwen,
             StubRecognizer("v2", "the hat sat")],
            grace: .seconds(2)
        )
        let second = try await disagreeingVote.transcribe([0.1, 0.2])
        #expect(second == "The hat sat.")

        // First call was cancelled well before its 120-step budget; second completed cleanly;
        // ModelBox never allowed concurrent access.
        #expect(probe.maxActive == 1)
        #expect(probe.cancelledCalls == 1)
        #expect(probe.completedCalls == 1)
        #expect(probe.stepsPerCall.count == 2)
        #expect(probe.stepsPerCall[0] < 30)
        #expect(probe.stepsPerCall[1] == 4)
    }

    @Test func preCancelledTaskSkipsBackendWork() async {
        let probe = DecodeProbe()
        let qwen = Qwen3ASRRecognizer { _, _, _ in
            _ = probe.enterCall()
            defer { probe.leaveCall(cancelled: false) }
            return "should not run"
        }

        let task = Task {
            try await Task.sleep(for: .milliseconds(50))
            return try await qwen.transcribe([])
        }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(probe.stepsPerCall.isEmpty)
    }

    @Test("prefillSlices splits long prompts into 2048-token chunks leaving the final token")
    func prefillSlicesSplitsLongPrompts() throws {
        var seen: [Range<Int>] = []
        let last = try Qwen3ASRRecognizer.prefillSlices(totalTokens: 5000, stepSize: 2048) { seen.append($0) }
        #expect(seen == [0..<2048, 2048..<4096, 4096..<4999])
        #expect(last == 4999..<5000)

        var singleSeen: [Range<Int>] = []
        let singleLast = try Qwen3ASRRecognizer.prefillSlices(totalTokens: 1, stepSize: 2048) { singleSeen.append($0) }
        #expect(singleSeen.isEmpty)
        #expect(singleLast == 0..<1)
    }

    @Test("prefillSlices stops between slices when cancelled")
    func prefillSlicesStopsOnCancellation() {
        var count = 0
        #expect(throws: CancellationError.self) {
            _ = try Qwen3ASRRecognizer.prefillSlices(
                totalTokens: 5000,
                stepSize: 2048,
                isCancelled: { count >= 1 }
            ) { _ in
                count += 1
            }
        }
        #expect(count == 1)
    }
}
