import Foundation
import LyreCore
import os

/// Several recognizers decode each segment at once and a word vote settles where they differ
/// (`TranscriptVote`): the first, primary, keeps its text wherever the others do not outvote it.
/// A voter that fails, or is still decoding `grace` after the primary finishes, sits that segment
/// out; with fewer than three readings the primary stands. Once the primary cannot be outvoted
/// regardless of still-running voters, waiting stops immediately and remaining voter tasks are
/// cancelled. Only the primary gets the vocabulary: the voters run unbiased.
public final class VotingRecognizer: Recognizer, @unchecked Sendable {
    public let recognizers: [any Recognizer]
    public let grace: Duration
    public var name: String { recognizers[0].name + "+vote" }
    public var maxSegmentSeconds: Double { recognizers.map(\.maxSegmentSeconds).min() ?? 24 }

    public init(_ recognizers: [any Recognizer], grace: Duration = .milliseconds(1200)) {
        precondition(!recognizers.isEmpty)
        self.recognizers = recognizers
        self.grace = grace
    }

    public func load() async throws {
        for r in recognizers { try await r.load() }
    }

    public func setVocabulary(_ terms: [String]) async throws {
        try await recognizers[0].setVocabulary(terms)
    }

    public func transcribe(_ samples: [Float]) async throws -> String {
        let texts = try await Self.collect(recognizers.map { r in { try await r.transcribe(samples) } }, grace: grace)
        return TranscriptVote.vote(texts.compactMap { $0 })
    }

    /// Run every job at once. Index 0 must succeed (its error is thrown); the others count only
    /// if they finish without error within `grace` of job 0. Returns early as soon as the
    /// remaining jobs cannot change the vote, and cancels any still-running jobs on exit.
    static func collect(_ jobs: [@Sendable () async throws -> String], grace: Duration) async throws -> [String?] {
        try await collect(jobs, grace: grace, clock: ContinuousClock())
    }

    static func collect<C: Clock>(
        _ jobs: [@Sendable () async throws -> String],
        grace: Duration,
        clock: C,
        onRecord: (@Sendable (Int) -> Void)? = nil,
        afterSnapshot: (@Sendable ([String?]) async -> Void)? = nil
    ) async throws -> [String?] where C.Duration == Duration {
        guard !jobs.isEmpty else { return [] }
        try Task.checkCancellation()
        let results = Results<C.Instant>(count: jobs.count)
        let (updates, updateContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let tasks = jobs.enumerated().map { i, job in
            Task {
                let outcome = await Result(catching: job)
                results.record(i, outcome, now: { clock.now })
                onRecord?(i)
                updateContinuation.yield(())
            }
        }
        return try await withTaskCancellationHandler {
            var timer: Task<Void, Never>?
            defer {
                timer?.cancel()
                updateContinuation.finish()
                for t in tasks { t.cancel() }
            }

            // Wait for job 0 via the cancellation-aware stream so an outer cancellation never
            // blocks behind a noncooperative primary task.
            var primaryEntry = results.primaryEntry()
            if primaryEntry == nil {
                for await _ in updates {
                    try Task.checkCancellation()
                    if let entry = results.primaryEntry() {
                        primaryEntry = entry
                        break
                    }
                }
            }
            try Task.checkCancellation()
            guard let primaryEntry else { throw CancellationError() }
            let primary = try primaryEntry.result.get()
            let deadline = primaryEntry.completedAt.advanced(by: max(grace, .zero))

            let initial = results.snapshot(primary: primary, deadline: deadline)
            if initial.done || grace <= .zero {
                try Task.checkCancellation()
                return initial.texts
            }
            await afterSnapshot?(initial.texts)
            try Task.checkCancellation()
            if clock.now < deadline {
                timer = Task {
                    do { try await clock.sleep(until: deadline, tolerance: nil) } catch { return }
                    updateContinuation.finish()
                }
                for await _ in updates {
                    try Task.checkCancellation()
                    let state = results.snapshot(primary: primary, deadline: deadline)
                    if state.done {
                        try Task.checkCancellation()
                        return state.texts
                    }
                    await afterSnapshot?(state.texts)
                    try Task.checkCancellation()
                    if clock.now >= deadline { break }
                }
            }
            try Task.checkCancellation()
            let final = results.snapshot(primary: primary, deadline: deadline)
            try Task.checkCancellation()
            return final.texts
        } onCancel: {
            updateContinuation.finish()
            for t in tasks { t.cancel() }
        }
    }

    final class Results<Instant: InstantProtocol & Sendable>: Sendable {
        struct Entry: Sendable {
            let result: Result<String, Error>
            let completedAt: Instant
        }

        private let state: OSAllocatedUnfairLock<[Entry?]>
        init(count: Int) { state = OSAllocatedUnfairLock(initialState: Array(repeating: nil, count: count)) }

        /// Captures the completion timestamp and stores the result inside the same lock
        /// acquisition so a concurrent deadline snapshot cannot observe a missing entry for a
        /// timestamp already taken before the deadline.
        func record(_ i: Int, _ r: Result<String, Error>, now: () -> Instant) {
            state.withLock { items in
                items[i] = Entry(result: r, completedAt: now())
            }
        }

        func set(_ i: Int, _ r: Result<String, Error>, at instant: Instant) {
            state.withLock { items in
                items[i] = Entry(result: r, completedAt: instant)
            }
        }

        func primaryEntry() -> Entry? {
            state.withLock { $0[0] }
        }

        func snapshot(primary: String, deadline: Instant) -> (done: Bool, texts: [String?]) {
            state.withLock { items in
                var voters: [String] = []
                var pending = 0
                var texts: [String?] = [primary]
                for i in 1..<items.count {
                    guard let entry = items[i] else {
                        pending += 1
                        texts.append(nil)
                        continue
                    }
                    guard entry.completedAt <= deadline else {
                        texts.append(nil)
                        continue
                    }
                    switch entry.result {
                    case .success(let s):
                        voters.append(s)
                        texts.append(s)
                    case .failure:
                        texts.append(nil)
                    }
                }
                let done = pending == 0 || TranscriptVote.isPrimaryDecided(primary: primary, voters: voters, pending: pending)
                return (done, texts)
            }
        }
    }
}

extension Result where Failure == Error {
    init(catching body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
