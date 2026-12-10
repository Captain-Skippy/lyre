import Foundation
import os
import Testing
@testable import LyreASR

/// A recognizer that answers after a delay, or fails.
final class StubRecognizer: Recognizer, @unchecked Sendable {
    let name: String
    let text: String?
    let delay: Duration
    var vocabulary: [String] = []
    private let state = State()

    actor State {
        var cancelled = false
        var completed = false
        func markCancelled() { cancelled = true }
        func markCompleted() { completed = true }
    }

    init(_ name: String, _ text: String?, delay: Duration = .zero) { self.name = name; self.text = text; self.delay = delay }
    func load() async throws {}
    func setVocabulary(_ terms: [String]) async throws { vocabulary = terms }
    func wasCancelled() async -> Bool { await state.cancelled }
    func didComplete() async -> Bool { await state.completed }

    func transcribe(_ samples: [Float]) async throws -> String {
        do {
            try await Task.sleep(for: delay)
        } catch is CancellationError {
            await state.markCancelled()
            throw CancellationError()
        }
        await state.markCompleted()
        guard let text else { throw RecognizerError.unavailable(name) }
        return text
    }
}

/// Polls briefly for an asynchronous cancellation side effect to settle.
func waitUntil(timeout: Duration = .milliseconds(500), _ condition: @escaping () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

@Suite struct VotingRecognizerTests {
    @Test func votersOutvoteThePrimary() async throws {
        let v = VotingRecognizer([StubRecognizer("p", "Press enter to choose Fren."), StubRecognizer("a", "Press enter to choose French."),
                                  StubRecognizer("b", "press enter to choose french")])
        #expect(try await v.transcribe([]) == "Press enter to choose French.")
        #expect(v.name == "p+vote")
    }

    @Test func lateOrFailedVoterSitsOut() async throws {
        let slow = StubRecognizer("b", "the hat", delay: .seconds(5))
        let late = VotingRecognizer([StubRecognizer("p", "the cat"), StubRecognizer("a", "the hat"), slow], grace: .milliseconds(50))
        let t0 = ContinuousClock.now
        #expect(try await late.transcribe([]) == "the cat")
        #expect(ContinuousClock.now - t0 < .seconds(1))
        #expect(await waitUntil { await slow.wasCancelled() })
        #expect(await !slow.didComplete())

        let failed = VotingRecognizer([StubRecognizer("p", "the cat"), StubRecognizer("a", "the hat"), StubRecognizer("b", nil)])
        #expect(try await failed.transcribe([]) == "the cat")
    }

    @Test func primaryFailureThrowsAndOnlyPrimaryIsBiased() async throws {
        let slowA = StubRecognizer("a", "x", delay: .seconds(5))
        let slowB = StubRecognizer("b", "x", delay: .seconds(5))
        let v = VotingRecognizer([StubRecognizer("p", nil), slowA, slowB])
        await #expect(throws: RecognizerError.self) { try await v.transcribe([]) }
        #expect(await waitUntil { let a = await slowA.wasCancelled(); let b = await slowB.wasCancelled(); return a && b })

        let p = StubRecognizer("p", "x"), a = StubRecognizer("a", "x")
        try await VotingRecognizer([p, a, StubRecognizer("b", "x")]).setVocabulary(["Kubernetes"])
        #expect(p.vocabulary == ["Kubernetes"] && a.vocabulary.isEmpty)
    }

    @Test func earlyExitOnAgreementSkipsSlowVoterAndCancelsIt() async throws {
        let primary = StubRecognizer("p", "Hello, world! Didn\u{2019}t stop.", delay: .milliseconds(10))
        let slow = StubRecognizer("slow", "something completely different", delay: .seconds(5))
        let fastVoter = StubRecognizer("v2", "hello world didn't stop", delay: .milliseconds(25))
        let v = VotingRecognizer([primary, slow, fastVoter], grace: .seconds(2))

        let t0 = ContinuousClock.now
        let out = try await v.transcribe([])
        let elapsed = ContinuousClock.now - t0

        #expect(out == "Hello, world! Didn\u{2019}t stop.")
        #expect(elapsed < .milliseconds(500))
        #expect(await waitUntil { await slow.wasCancelled() })
        #expect(await !slow.didComplete())
    }

    @Test func earlyExitWhenFastVoterFinishesBeforePrimary() async throws {
        let primary = StubRecognizer("p", "Check the status.", delay: .milliseconds(30))
        let slow = StubRecognizer("slow", "wrong words", delay: .seconds(5))
        let fastVoter = StubRecognizer("v2", "check the status", delay: .zero)
        let v = VotingRecognizer([primary, slow, fastVoter], grace: .seconds(2))

        let t0 = ContinuousClock.now
        let out = try await v.transcribe([])
        let elapsed = ContinuousClock.now - t0

        #expect(out == "Check the status.")
        #expect(elapsed < .milliseconds(500))
        #expect(await waitUntil { await slow.wasCancelled() })
    }

    @Test func earlyExitOnEmptyAgreement() async throws {
        let primary = StubRecognizer("p", "", delay: .zero)
        let slow = StubRecognizer("slow", "Thank you.", delay: .seconds(5))
        let fastVoter = StubRecognizer("v2", "...", delay: .milliseconds(10))
        let v = VotingRecognizer([primary, slow, fastVoter], grace: .seconds(2))

        let t0 = ContinuousClock.now
        #expect(try await v.transcribe([]) == "")
        #expect(ContinuousClock.now - t0 < .milliseconds(500))
        #expect(await waitUntil { await slow.wasCancelled() })
    }

    @Test func earlyExitWhenVoterFailurePreventsMajority() async throws {
        let primary = StubRecognizer("p", "The cat sat.", delay: .zero)
        let failing = StubRecognizer("a", nil, delay: .milliseconds(15))
        let slow = StubRecognizer("b", "The hat sat.", delay: .seconds(5))
        let v = VotingRecognizer([primary, failing, slow], grace: .seconds(2))

        let t0 = ContinuousClock.now
        #expect(try await v.transcribe([]) == "The cat sat.")
        #expect(ContinuousClock.now - t0 < .milliseconds(500))
        #expect(await waitUntil { await slow.wasCancelled() })
    }

    @Test func disagreementStillWaitsForSlowVoterWithinGrace() async throws {
        let primary = StubRecognizer("p", "The cat sat.", delay: .zero)
        let slow = StubRecognizer("slow", "The hat sat.", delay: .milliseconds(80))
        let fastVoter = StubRecognizer("v2", "the hat sat", delay: .milliseconds(10))
        let v = VotingRecognizer([primary, slow, fastVoter], grace: .seconds(1))

        let out = try await v.transcribe([])
        #expect(out == "The hat sat.")
        #expect(await slow.didComplete())
        #expect(await !slow.wasCancelled())
    }

    @Test func nonCanonicalPrimaryWaitsForFullVote() async throws {
        let primary = StubRecognizer("p", "Wait — what?", delay: .zero)
        let slow = StubRecognizer("slow", "Wait what?", delay: .milliseconds(40))
        let fastVoter = StubRecognizer("v2", "wait what", delay: .zero)
        let v = VotingRecognizer([primary, slow, fastVoter], grace: .seconds(1))

        let out = try await v.transcribe([])
        #expect(out == "Wait what?")
        #expect(await slow.didComplete())
    }

    @Test("Outer cancellation does not wait for a noncooperative primary")
    func outerCancellationDoesNotWaitForNoncooperativePrimary() async {
        let start = ContinuousClock.now
        let task = Task {
            try await VotingRecognizer.collect([
                {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        Task.detached {
                            try? await Task.sleep(for: .milliseconds(300))
                            cont.resume()
                        }
                    }
                    return "never"
                },
                { "voter one" },
                { "voter two" },
            ], grace: .seconds(1))
        }
        try? await Task.sleep(for: .milliseconds(25))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("expected CancellationError")
        } catch is CancellationError {
            // expected
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(ContinuousClock.now - start < .milliseconds(150))
    }

    @Test("Voter finishing after grace deadline is excluded from snapshot")
    func voterFinishingAfterGraceDeadlineIsExcluded() {
        let results = VotingRecognizer.Results<ContinuousClock.Instant>(count: 3)
        let t0 = ContinuousClock.now
        results.set(0, .success("primary"), at: t0)
        results.set(1, .success("override"), at: t0 + .milliseconds(1))
        results.set(2, .success("override"), at: t0 + .milliseconds(25))
        let snap = results.snapshot(primary: "primary", deadline: t0 + .milliseconds(5))
        #expect(snap.texts == ["primary", "override", nil])
    }

    @Test("Collector includes in-grace voters when deadline crosses right after snapshot")
    func collectorIncludesInGraceVotersWhenDeadlineCrossesAfterSnapshot() async throws {
        // Case 1: deadline crosses right after an in-loop state snapshot that already contains
        // voter 1, while voter 2 finishes inside the grace window before the deadline.
        do {
            let clock = ManualClock()
            let v1Gate = AsyncGate()
            let v2Gate = AsyncGate()
            let v2Recorded = AsyncGate()
            let triggered = OSAllocatedUnfairLock(initialState: false)

            let driver = Task {
                await clock.waitForSleeper()
                clock.set(to: .milliseconds(20))
                v1Gate.open()
            }

            let out = try await VotingRecognizer.collect(
                [
                    { "primary" },
                    {
                        await v1Gate.wait()
                        return "override"
                    },
                    {
                        await v2Gate.wait()
                        return "override"
                    },
                ],
                grace: .milliseconds(100),
                clock: clock,
                onRecord: { i in
                    if i == 2 { v2Recorded.open() }
                },
                afterSnapshot: { texts in
                    guard texts == ["primary", "override", nil] else { return }
                    let shouldRun = triggered.withLock { ran -> Bool in
                        if ran { return false }
                        ran = true
                        return true
                    }
                    guard shouldRun else { return }
                    clock.set(to: .milliseconds(35))
                    v2Gate.open()
                    await v2Recorded.wait()
                    clock.advance(to: .milliseconds(100))
                }
            )
            await driver.value
            #expect(triggered.withLock { $0 })
            #expect(out == ["primary", "override", "override"])
        }

        // Case 2: deadline crosses right after the initial snapshot while both voters finish
        // inside the grace window.
        do {
            let clock = ManualClock()
            let v1Gate = AsyncGate()
            let v2Gate = AsyncGate()
            let v1Recorded = AsyncGate()
            let v2Recorded = AsyncGate()
            let triggered = OSAllocatedUnfairLock(initialState: false)

            let out = try await VotingRecognizer.collect(
                [
                    { "primary" },
                    {
                        await v1Gate.wait()
                        return "override"
                    },
                    {
                        await v2Gate.wait()
                        return "override"
                    },
                ],
                grace: .milliseconds(100),
                clock: clock,
                onRecord: { i in
                    if i == 1 { v1Recorded.open() }
                    if i == 2 { v2Recorded.open() }
                },
                afterSnapshot: { texts in
                    guard texts == ["primary", nil, nil] else { return }
                    let shouldRun = triggered.withLock { ran -> Bool in
                        if ran { return false }
                        ran = true
                        return true
                    }
                    guard shouldRun else { return }
                    clock.set(to: .milliseconds(35))
                    v1Gate.open()
                    v2Gate.open()
                    await v1Recorded.wait()
                    await v2Recorded.wait()
                    clock.advance(to: .milliseconds(100))
                }
            )
            #expect(triggered.withLock { $0 })
            #expect(out == ["primary", "override", "override"])
        }
    }

    @Test("Collector excludes voter finishing after deadline even when timer is delayed")
    func collectorExcludesLateVoterWithControlledClock() async throws {
        let clock = ManualClock()
        let v1Gate = AsyncGate()
        let v2Gate = AsyncGate()
        let v2Recorded = AsyncGate()
        let triggered = OSAllocatedUnfairLock(initialState: false)

        let driver = Task {
            await clock.waitForSleeper()
            clock.set(to: .milliseconds(20))
            v1Gate.open()
        }

        let out = try await VotingRecognizer.collect(
            [
                { "primary" },
                {
                    await v1Gate.wait()
                    return "override"
                },
                {
                    await v2Gate.wait()
                    return "override"
                },
            ],
            grace: .milliseconds(100),
            clock: clock,
            onRecord: { i in
                if i == 2 { v2Recorded.open() }
            },
            afterSnapshot: { texts in
                guard texts == ["primary", "override", nil] else { return }
                let shouldRun = triggered.withLock { ran -> Bool in
                    if ran { return false }
                    ran = true
                    return true
                }
                guard shouldRun else { return }
                // Advance past the 100 ms deadline while the collector is paused and wait until
                // voter 2 has stored its post-deadline entry so the final snapshot must filter it.
                clock.set(to: .milliseconds(120))
                v2Gate.open()
                await v2Recorded.wait()
                clock.wakeSleepers()
            }
        )
        await driver.value
        #expect(triggered.withLock { $0 })
        #expect(out == ["primary", "override", nil])
    }
}

private final class AsyncGate: Sendable {
    private struct State {
        var opened = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func wait() async {
        await withCheckedContinuation { cont in
            let immediate = state.withLock { s -> Bool in
                if s.opened { return true }
                s.waiters.append(cont)
                return false
            }
            if immediate { cont.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.opened = true
            let w = s.waiters
            s.waiters.removeAll()
            return w
        }
        for w in waiters { w.resume() }
    }
}

private struct ManualInstant: InstantProtocol {
    var elapsed: Duration

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.elapsed < rhs.elapsed }
    func advanced(by duration: Duration) -> Self { Self(elapsed: elapsed + duration) }
    func duration(to other: Self) -> Duration { other.elapsed - elapsed }
}

private final class ManualClock: Clock, Sendable {
    typealias Instant = ManualInstant
    typealias Duration = Swift.Duration

    private struct State {
        var now = ManualInstant(elapsed: .zero)
        var sleepers: [(id: UUID, deadline: ManualInstant, cont: CheckedContinuation<Void, Error>)] = []
        var sleeperRegisteredWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    var minimumResolution: Duration { .nanoseconds(1) }

    var now: ManualInstant {
        state.withLock { $0.now }
    }

    func waitForSleeper() async {
        await withCheckedContinuation { cont in
            let immediate = state.withLock { s -> Bool in
                if !s.sleepers.isEmpty { return true }
                s.sleeperRegisteredWaiters.append(cont)
                return false
            }
            if immediate { cont.resume() }
        }
    }

    func set(to elapsed: Duration) {
        state.withLock { $0.now = ManualInstant(elapsed: elapsed) }
    }

    func advance(to elapsed: Duration) {
        set(to: elapsed)
        wakeSleepers()
    }

    func wakeSleepers() {
        let ready = state.withLock { s -> [CheckedContinuation<Void, Error>] in
            var ready: [CheckedContinuation<Void, Error>] = []
            s.sleepers.removeAll { sleeper in
                if s.now >= sleeper.deadline {
                    ready.append(sleeper.cont)
                    return true
                }
                return false
            }
            return ready
        }
        for cont in ready { cont.resume() }
    }

    func sleep(until deadline: ManualInstant, tolerance: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let (action, regWaiters) = state.withLock { s -> (Int, [CheckedContinuation<Void, Never>]) in
                    if Task.isCancelled { return (2, []) }
                    if s.now >= deadline { return (1, []) }
                    s.sleepers.append((id, deadline, cont))
                    let rw = s.sleeperRegisteredWaiters
                    s.sleeperRegisteredWaiters.removeAll()
                    return (0, rw)
                }
                for w in regWaiters { w.resume() }
                if action == 1 {
                    cont.resume()
                } else if action == 2 {
                    cont.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let cancelled = state.withLock { s -> CheckedContinuation<Void, Error>? in
                guard let idx = s.sleepers.firstIndex(where: { $0.id == id }) else { return nil }
                return s.sleepers.remove(at: idx).cont
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }
}
