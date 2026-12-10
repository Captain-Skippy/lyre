import Foundation
import MLX
import MLXNN
import MLXAudioSTT

/// Qwen3-ASR through MLX on the GPU. Biasing is context text in the model's system prompt.
public final class Qwen3ASRRecognizer: Recognizer, @unchecked Sendable {
    public let repo: String
    public var name: String { "qwen3-asr-" + (repo.contains("0.6B") ? "0.6b" : "1.7b") + (repo.hasSuffix("4bit") ? "-4bit" : "") }
    private let box: ModelBox
    private var context = ""
    /// Output tokens allowed per second of audio; nil: 1024 per call. A cap stops a hallucinated
    /// run on quiet audio from holding the GPU for seconds.
    public var maxTokensPerSecond: Double?

    static let eosTokenIds: Set<Int> = [151645, 151643]

    /// Pluggable decode backend so unit tests can exercise cooperative cancellation and
    /// `ModelBox` serialization without loading model weights.
    typealias DecodeBackend = @Sendable (_ samples: [Float], _ context: String, _ maxTokens: Int) throws -> String

    actor ModelBox {
        private var model: Qwen3ASRModel?
        private var customBackend: DecodeBackend?

        init(backend: DecodeBackend? = nil) {
            self.customBackend = backend
        }

        func set(_ m: Qwen3ASRModel) { model = m }

        func run(_ samples: [Float], context: String, maxTokens: Int) throws -> String {
            try Task.checkCancellation()
            if let customBackend {
                return try customBackend(samples, context, maxTokens)
            }
            guard let model else { throw RecognizerError.notLoaded("qwen3-asr") }
            return try Qwen3ASRRecognizer.decode(model: model, samples: samples, context: context, maxTokens: maxTokens)
        }
    }

    public init(repo: String = "mlx-community/Qwen3-ASR-1.7B-8bit") {
        self.repo = repo
        self.box = ModelBox()
    }

    init(repo: String = "mlx-community/Qwen3-ASR-1.7B-8bit", backend: @escaping DecodeBackend) {
        self.repo = repo
        self.box = ModelBox(backend: backend)
    }

    public func load() async throws {
        await box.set(try await Qwen3ASRModel.fromPretrained(repo))
        try await warmUp()
    }

    public func setVocabulary(_ terms: [String]) async throws {
        context = terms.isEmpty ? "" : "Names and terms the speaker uses: " + terms.joined(separator: ", ") + "."
    }

    public func transcribe(_ samples: [Float]) async throws -> String {
        try Task.checkCancellation()
        let cap = maxTokensPerSecond.map { min(1024, 32 + Int($0 * Double(samples.count) / 16_000)) } ?? 1024
        return try await box.run(samples, context: context, maxTokens: cap).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Greedy autoregressive token loop with cooperative cancellation between steps,
    /// EOS stopping, and repetition-loop backstop matching `Qwen3ASRModel.generate`.
    static func decodeTokens(
        maxTokens: Int,
        eosTokenIds: Set<Int> = Qwen3ASRRecognizer.eosTokenIds,
        isCancelled: () -> Bool = { Task.isCancelled },
        firstToken: () throws -> Int,
        nextToken: (Int) throws -> Int,
        onPeriodicCleanup: () -> Void = {}
    ) throws -> [Int] {
        guard maxTokens > 0 else { return [] }
        if isCancelled() { throw CancellationError() }
        var token = try firstToken()
        var generated: [Int] = []
        for tokenIndex in 0..<maxTokens {
            if isCancelled() { throw CancellationError() }
            if eosTokenIds.contains(token) { break }
            generated.append(token)

            // Match Qwen3ASRModel's greedy repetition backstop: if the last 24 tokens use at most
            // 3 distinct token IDs, stop to prevent runaway decoding.
            if generated.count >= 24 && Set(generated.suffix(24)).count <= 3 {
                break
            }
            if tokenIndex == maxTokens - 1 { break }
            if isCancelled() { throw CancellationError() }

            token = try nextToken(token)
            if tokenIndex > 0 && tokenIndex % 256 == 0 {
                onPeriodicCleanup()
            }
        }
        return generated
    }

    static let prefillStepSize = 2048

    /// Run chunked prefill ranges matching `Qwen3ASRModel.generate` (leaving the final prompt
    /// token for `firstToken`), checking cancellation before every slice so long prompts stay
    /// bounded in peak memory and abort promptly when cancelled.
    static func prefillSlices(
        totalTokens: Int,
        stepSize: Int = prefillStepSize,
        isCancelled: () -> Bool = { Task.isCancelled },
        runSlice: (Range<Int>) throws -> Void
    ) throws -> Range<Int> {
        precondition(totalTokens > 0 && stepSize > 0)
        var processedTokens = 0
        while totalTokens - processedTokens > 1 {
            if isCancelled() { throw CancellationError() }
            let remaining = (totalTokens - processedTokens) - 1
            let n = min(stepSize, remaining)
            try runSlice(processedTokens..<(processedTokens + n))
            processedTokens += n
        }
        if isCancelled() { throw CancellationError() }
        return processedTokens..<totalTokens
    }

    private static func tokenEmbedding(for model: Qwen3ASRModel) -> Embedding? {
        guard case .value(let textModel) = model.children()["model"],
              case .value(let embed) = textModel.children()["embed_tokens"],
              let embedding = embed as? Embedding
        else { return nil }
        return embedding
    }

    /// Cooperatively cancellable decode over `Qwen3ASRModel`. Preserves 2,048-token chunked
    /// prefill and checks `Task.isCancelled` before chunking, after preprocessing, between
    /// prefill slices, and between every decode step so an abandoned voter releases the GPU
    /// promptly without leaving cached state behind.
    private static func decode(
        model: Qwen3ASRModel,
        samples: [Float],
        context: String,
        maxTokens: Int
    ) throws -> String {
        guard let tokenizer = model.tokenizer else { throw RecognizerError.notLoaded("qwen3-asr") }
        try Task.checkCancellation()

        let chunks = splitAudioIntoChunks(MLXArray(samples), sampleRate: model.sampleRate)
        var allTexts: [String] = []
        var remainingTokens = maxTokens

        for (chunkAudio, _) in chunks {
            if remainingTokens <= 0 { break }
            try Task.checkCancellation()

            let chunkTokens: [Int] = try {
                defer { Memory.clearCache() }
                return try {
                    let (inputFeatures, featureAttentionMask, numAudioTokens) = model.preprocessAudio(chunkAudio)
                    let inputIds = model.buildPrompt(
                        numAudioTokens: numAudioTokens,
                        context: context,
                        language: "English"
                    )
                    try Task.checkCancellation()

                    let cache = model.makeCache()
                    let firstLogits: MLXArray
                    if let embedding = tokenEmbedding(for: model), inputIds.dim(1) > 0 {
                        let audioFeatures = model.getAudioFeatures(
                            inputFeatures,
                            featureAttentionMask: featureAttentionMask
                        )
                        eval(audioFeatures)
                        try Task.checkCancellation()

                        let embeds = embedding(inputIds)
                        let inputsEmbeds = model.mergeAudioFeatures(
                            inputsEmbeds: embeds,
                            audioFeatures: audioFeatures.asType(embeds.dtype),
                            inputIds: inputIds
                        )
                        let lastRange = try prefillSlices(totalTokens: inputIds.dim(1)) { range in
                            let chunkIds = inputIds[0..., range]
                            let chunkEmbeds = inputsEmbeds[0..., range, 0...]
                            let chunkLogits = model.callAsFunction(
                                inputIds: chunkIds,
                                inputEmbeddings: chunkEmbeds,
                                cache: cache
                            )
                            eval(chunkLogits)
                            Memory.clearCache()
                        }
                        let lastIds = inputIds[0..., lastRange]
                        let lastEmbeds = inputsEmbeds[0..., lastRange, 0...]
                        firstLogits = model.callAsFunction(
                            inputIds: lastIds,
                            inputEmbeddings: lastEmbeds,
                            cache: cache
                        )
                    } else {
                        firstLogits = model.callAsFunction(
                            inputIds: inputIds,
                            inputFeatures: inputFeatures,
                            featureAttentionMask: featureAttentionMask,
                            cache: cache
                        )
                    }

                    return try decodeTokens(
                        maxTokens: remainingTokens,
                        firstToken: {
                            firstLogits[0..., -1, 0...].argMax(axis: -1).item(Int.self)
                        },
                        nextToken: { prev in
                            let nextInput = MLXArray([Int32(prev)]).expandedDimensions(axis: 0)
                            let nextLogits = model.callAsFunction(inputIds: nextInput, cache: cache)
                            return nextLogits[0..., -1, 0...].argMax(axis: -1).item(Int.self)
                        },
                        onPeriodicCleanup: {
                            Memory.clearCache()
                        }
                    )
                }()
            }()

            let text = tokenizer.decode(tokens: chunkTokens).trimmingCharacters(in: .whitespacesAndNewlines)
            allTexts.append(text)
            remainingTokens -= chunkTokens.count
        }

        return allTexts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
