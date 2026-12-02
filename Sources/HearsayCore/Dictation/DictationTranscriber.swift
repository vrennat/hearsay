@preconcurrency import AVFoundation
import FluidAudio
import Foundation

public struct DictationResult: Sendable, Equatable {
    /// Text to paste: Parakeet, then glossary, then filler removal when cleanup is on.
    public let text: String
    /// Parakeet's text before glossary and cleanup.
    public let rawText: String
    public let clipSeconds: Double
    /// Wall time from `transcribe` call to result.
    public let seconds: Double
}

/// Dictation path (spec, Dictation): its own streaming Parakeet for the bubble and its own batch
/// Parakeet for the final text, so a meeting being transcribed never blocks it. Saves nothing; logs
/// lengths and timings only.
public actor DictationTranscriber {
    public static let minimumClipSeconds = 0.3
    private static let log = HearsayCore.logger("dictation")

    private let batch = ParakeetTranscriber()
    private var streaming: StreamingUnifiedAsrManager?
    private var streamingActive = false
    private var configuredVocabTerms: [String] = []
    public var glossary: Glossary
    public var extraNames: [String]
    public var cleanup: Bool

    public init(glossary: Glossary = Glossary(entries: []), extraNames: [String] = [], cleanup: Bool = false) {
        self.glossary = glossary; self.extraNames = extraNames; self.cleanup = cleanup
    }

    public func configure(glossary: Glossary, extraNames: [String] = [], cleanup: Bool) {
        self.glossary = glossary; self.extraNames = extraNames; self.cleanup = cleanup
    }

    /// Loads both models now (otherwise the first press pays for it).
    public func prepare() async throws {
        try await batch.load()
        _ = try await streamingEngine()
    }

    /// Releases loaded dictation models after long idle periods.
    public func unload() async {
        guard !streamingActive else { return }
        streaming = nil
        configuredVocabTerms = []
        await batch.unload()
        Self.log.info("Dictation models unloaded")
    }

    /// Final text for a finished 16 kHz mono clip. Clips under 0.3 s return empty text.
    public func transcribe(_ clip: [Float]) async throws -> DictationResult {
        let start = Date()
        let clipSeconds = Double(clip.count) / 16_000
        guard clipSeconds >= Self.minimumClipSeconds else {
            return DictationResult(text: "", rawText: "", clipSeconds: clipSeconds, seconds: 0)
        }
        let vocab = VocabBooster.context(glossary: glossary, extraNames: extraNames)
        let raw = try await batch.transcribe(
            clip,
            vocabulary: vocab,
            thresholds: VocabBooster.dictationThresholds
        ).text.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = glossary.apply(raw)
        if cleanup { text = TextCleaner.clean(text) }
        let elapsed = Date().timeIntervalSince(start)
        Self.log.info("Dictation \(clipSeconds, format: .fixed(precision: 2))s clip -> \(text.count) chars in \(elapsed, format: .fixed(precision: 3))s")
        return DictationResult(text: text, rawText: raw, clipSeconds: clipSeconds, seconds: elapsed)
    }

    // MARK: Streaming bubble

    /// Starts a streaming session; `onPartial` gets the whole running text (hop to the main actor for UI).
    public func startStreaming(onPartial: @escaping @Sendable (String) -> Void) async throws {
        let asr = try await streamingEngine()
        if let vocab = VocabBooster.context(glossary: glossary, extraNames: extraNames) {
            let sig = vocab.terms.map { "\($0.text)|\($0.aliases?.joined(separator: ",") ?? "")" }
            if sig != configuredVocabTerms, let ctc = await VocabBooster.shared.modelsIfAvailable() {
                try? await asr.configureVocabularyBoosting(
                    vocabulary: vocab,
                    ctcModels: ctc,
                    thresholds: VocabBooster.dictationThresholds
                )
                configuredVocabTerms = sig
            }
        }
        try await asr.reset()
        await asr.setPartialTranscriptCallback(onPartial)
        streamingActive = true
    }

    /// Appends 16 kHz mono samples to the streaming session and decodes what is complete.
    public func appendStreaming(_ samples: [Float]) async throws {
        guard streamingActive, let asr = streaming, !samples.isEmpty else { return }
        try await asr.appendAudio(LiveTranscriber.pcmBuffer(samples))
        try await asr.processBufferedAudio()
    }

    /// Ends the streaming session and returns its text. The final paste text comes from `transcribe`.
    @discardableResult
    public func endStreaming() async -> String {
        guard streamingActive, let asr = streaming else { return "" }
        streamingActive = false
        var text = await asr.getPartialTranscript()
        if let final = try? await asr.finish() { text = final }
        await asr.setPartialTranscriptCallback { _ in }
        return text
    }

    private func streamingEngine() async throws -> StreamingUnifiedAsrManager {
        if let streaming { return streaming }
        // Prefer the 640 ms low-latency streaming tier ([70, 7, 1]); fall back to [70, 7, 7] (1120 ms)
        // if offline and only the meeting tier is cached on disk.
        let fast = StreamingUnifiedAsrManager(config: UnifiedConfig(leftFrames: 70, chunkFrames: 7, rightFrames: 1))
        do {
            try await fast.loadModels()
            streaming = fast
            return fast
        } catch {
            Self.log.warning("640 ms dictation tier unavailable, falling back to 1120 ms tier: \(String(describing: error), privacy: .public)")
            let fallback = StreamingUnifiedAsrManager(config: UnifiedConfig(leftFrames: 70, chunkFrames: 7, rightFrames: 7))
            try await fallback.loadModels()
            streaming = fallback
            return fallback
        }
    }
}
