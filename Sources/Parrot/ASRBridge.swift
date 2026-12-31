import Foundation
import MLXAudioSTT
import MLXAudioCore
import MLX
import ParrotCore

final class ASRBridge {
    enum State: Equatable { case idle, downloading(Double), loading, ready, error(String) }

    private(set) var state: State = .idle
    var onStateChange: ((State) -> Void)?

    private var model: (any STTGenerationModel)?
    private var qwen3Model: Qwen3ASRModel?
    private var loadGeneration = 0
    private let queue = DispatchQueue(label: "com.parrot.asr", qos: .userInitiated)

    private var streamSession: StreamingInferenceSession?
    private var streamTask: Task<Void, Never>?

    func start(model modelId: String, customModelDirectory: URL? = nil, useHFMirror: Bool = false) {
        stop()
        let generation = loadGeneration
        setState(.loading)

        let kind: AppConfig.ModelFamily.Kind
        if customModelDirectory != nil {
            kind = .qwen3ASR
        } else {
            guard let family = AppConfig.modelFamilies.first(where: { $0.hasVariant(modelId) }) else {
                setState(.error("Unknown model: \(modelId)"))
                return
            }
            kind = family.kind
        }

        Task.detached { [weak self] in
            do {
                let directory: URL
                if let customDir = customModelDirectory {
                    guard HuggingFaceModelStore.isComplete(customDir, requiredFiles: ["config.json"]) else {
                        throw NSError(
                            domain: "ASRBridge",
                            code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "Invalid local model directory: \(customDir.path)"]
                        )
                    }
                    directory = customDir
                } else {
                    directory = try await HuggingFaceModelStore.directory(
                        for: modelId, useHFMirror: useHFMirror
                    )
                }
                let loaded: any STTGenerationModel = try await Self.load(kind: kind, directory: directory)
                let qwen3 = loaded as? Qwen3ASRModel
                // Pre-compile Metal kernels on 1s of silence so the first real dictation has no stall.
                if let qwen3 {
                    _ = qwen3.generate(
                        audio: MLXArray([Float](repeating: 0, count: 16_000)),
                        maxTokens: 4,
                        temperature: 0.0
                    )
                }
                DispatchQueue.main.async {
                    guard let self, self.loadGeneration == generation else { return }
                    self.model = loaded
                    self.qwen3Model = qwen3
                    self.setState(.ready)
                }
            } catch {
                let msg = error.localizedDescription
                NSLog("[ASR] Failed to load model: %@", msg)
                DispatchQueue.main.async {
                    guard let self, self.loadGeneration == generation else { return }
                    self.setState(.error(msg))
                }
            }
        }
    }

    private static func load(
        kind: AppConfig.ModelFamily.Kind,
        directory: URL
    ) async throws -> any STTGenerationModel {
        switch kind {
        case .qwen3ASR:         return try await Qwen3ASRModel.fromModelDirectory(directory)
        case .parakeet:         return try ParakeetModel.fromDirectory(directory)
        case .voxtralRealtime:  return try VoxtralRealtimeModel.fromDirectory(directory)
        case .glmASR:           return try await GLMASRModel.fromModelDirectory(directory)
        case .graniteSpeech:    return try await GraniteSpeechModel.fromModelDirectory(directory)
        case .cohereTranscribe: return try CohereTranscribeModel.fromDirectory(directory)
        }
    }

    func stop() {
        loadGeneration += 1
        cancelStream()
        model = nil
        qwen3Model = nil
        ModelMemory.releaseCachedBuffers(reason: "ASR stop")
        setState(.idle)
    }

    // MARK: - Streaming

    var supportsStreaming: Bool { qwen3Model != nil }

    func startStream(language: String?, onUpdate: @escaping (String, String) -> Void) {
        guard let qwen3 = qwen3Model else { return }

        cancelStream()

        let lang = (language ?? "").isEmpty ? "auto" : language!
        let config = StreamingConfig(
            decodeIntervalSeconds: 0.8,
            delayPreset: .realtime,
            language: lang
        )
        let session = StreamingInferenceSession(model: qwen3, config: config)
        streamSession = session

        streamTask = Task { [weak self] in
            for await event in session.events {
                switch event {
                case .displayUpdate(let confirmed, let provisional):
                    let c = LoopDetector.collapseLoop(confirmed)
                    let p = LoopDetector.collapseLoop(provisional)
                    DispatchQueue.main.async { onUpdate(c, p) }
                case .ended(let fullText):
                    let final = LoopDetector.collapseLoop(fullText)
                    DispatchQueue.main.async { onUpdate(final, "") }
                default:
                    break
                }
            }
            DispatchQueue.main.async { self?.streamSession = nil }
        }
    }

    func feedSamples(_ samples: [Float]) {
        streamSession?.feedAudio(samples: samples)
    }

    func stopStream(completion: @escaping (String) -> Void) {
        guard let session = streamSession else {
            completion("")
            return
        }

        let task = Task { [weak self] in
            session.stop()
            var finalText = ""
            for await event in session.events {
                if case .ended(let text) = event {
                    finalText = text
                }
            }
            DispatchQueue.main.async {
                self?.streamSession = nil
                self?.streamTask = nil
                completion(finalText)
            }
        }
        _ = task
    }

    func cancelStream() {
        streamSession?.cancel()
        streamTask?.cancel()
        streamSession = nil
        streamTask = nil
    }

    // MARK: - Batch (fallback for non-Qwen3 models)

    func transcribe(
        samples: [Float],
        language: String?,
        vocabulary: [String] = [],
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        guard let model = self.model else {
            completion(.failure(NSError(domain: "ASR", code: -2, userInfo: [NSLocalizedDescriptionKey: "Model not loaded"])))
            return
        }
        guard Loudness.containsSpeech(samples) else {
            DispatchQueue.main.async { completion(.success("")) }
            return
        }
        let qwen3 = self.qwen3Model
        let context = vocabulary.joined(separator: ", ")

        queue.async {
            let audioArray = MLXArray(samples)
            let rawText: String
            if let qwen3 {
                let lang = (language ?? "").isEmpty ? nil : language
                let output = qwen3.generate(
                    audio: audioArray,
                    temperature: 0.0,
                    context: context,
                    language: lang
                )
                rawText = output.text
            } else if let lang = language, !lang.isEmpty {
                let d = model.defaultGenerationParameters
                let params = STTGenerateParameters(
                    maxTokens: d.maxTokens,
                    temperature: d.temperature,
                    topP: d.topP,
                    topK: d.topK,
                    verbose: d.verbose,
                    language: lang,
                    chunkDuration: d.chunkDuration,
                    minChunkDuration: d.minChunkDuration
                )
                rawText = model.generate(audio: audioArray, generationParameters: params).text
            } else {
                rawText = model.generate(audio: audioArray).text
            }

            let cleaned = LoopDetector.isVocabularyEcho(rawText, vocabulary: vocabulary)
                ? ""
                : LoopDetector.collapseLoop(rawText)

            DispatchQueue.main.async {
                completion(.success(cleaned))
            }
        }
    }

    func transcribe(
        audioPath: String,
        language: String?,
        vocabulary: [String] = [],
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        guard let model = self.model else {
            completion(.failure(NSError(domain: "ASR", code: -2, userInfo: [NSLocalizedDescriptionKey: "Model not loaded"])))
            return
        }
        let qwen3 = self.qwen3Model
        let context = vocabulary.joined(separator: ", ")

        queue.async {
            do {
                let url = URL(fileURLWithPath: audioPath)
                let (_, audioArray) = try loadAudioArray(from: url, sampleRate: 16000)

                let output: STTOutput
                if let qwen3 {
                    let lang = (language ?? "").isEmpty ? nil : language
                    output = qwen3.generate(
                        audio: audioArray,
                        temperature: 0.0,
                        context: context,
                        language: lang
                    )
                } else if let lang = language, !lang.isEmpty {
                    let d = model.defaultGenerationParameters
                    let params = STTGenerateParameters(
                        maxTokens: d.maxTokens,
                        temperature: d.temperature,
                        topP: d.topP,
                        topK: d.topK,
                        verbose: d.verbose,
                        language: lang,
                        chunkDuration: d.chunkDuration,
                        minChunkDuration: d.minChunkDuration
                    )
                    output = model.generate(audio: audioArray, generationParameters: params)
                } else {
                    output = model.generate(audio: audioArray)
                }

                let cleaned = LoopDetector.isVocabularyEcho(output.text, vocabulary: vocabulary)
                    ? ""
                    : LoopDetector.collapseLoop(output.text)

                DispatchQueue.main.async {
                    completion(.success(cleaned))
                }
            } catch {
                NSLog("[ASR] Transcription error: %@", error.localizedDescription)
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    func reload(model modelId: String, customModelDirectory: URL? = nil, useHFMirror: Bool = false) {
        start(model: modelId, customModelDirectory: customModelDirectory, useHFMirror: useHFMirror)
    }

    func waitForIdle(_ done: @escaping () -> Void) {
        queue.async { done() }
    }

    private func setState(_ s: State) {
        state = s
        onStateChange?(s)
    }

    deinit { stop() }
}
