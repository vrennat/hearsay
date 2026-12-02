import FluidAudio
import Foundation

public struct TranscribedWords: Sendable {
    public let text: String
    public let words: [Word]
}

/// Batch Parakeet TDT v3 through FluidAudio. Parakeet is the only engine (spec amendment 2026-10-23).
public actor ParakeetTranscriber {
    public static let engineName = "parakeet"
    private static let log = HearsayCore.logger("parakeet")

    private var manager: AsrManager?
    private var decoderLayers = 2

    public init() {}

    /// Loads the models, downloading them on first run (the app's only network use).
    public func load() async throws {
        guard manager == nil else { return }
        let models = try await AsrModels.downloadAndLoad(version: .v3)
        let m = AsrManager(config: .default)
        try await m.loadModels(models)
        decoderLayers = models.version.decoderLayers
        manager = m
        Self.log.info("Parakeet v3 loaded")
    }

    /// Releases the loaded CoreML ASR models when Hearsay is idle.
    public func unload() {
        guard manager != nil else { return }
        manager = nil
        Self.log.info("Parakeet v3 unloaded")
    }

    /// Transcribes mono 16 kHz samples, optionally rescoring candidate sound-alikes with CTC 110M.
    /// Word times are seconds from the first sample.
    public func transcribe(
        _ samples: [Float],
        vocabulary: CustomVocabularyContext? = nil,
        thresholds: VocabularyBoostingSession.Thresholds = .default
    ) async throws -> TranscribedWords {
        try await load()
        guard let manager else { return TranscribedWords(text: "", words: []) }
        // FluidAudio rejects clips under 0.3 s; pad anything under 1 s with trailing silence.
        var input = samples
        if input.count < 16_000 { input += [Float](repeating: 0, count: 16_000 - input.count) }
        var state = TdtDecoderState.make(decoderLayers: decoderLayers)
        let result = try await manager.transcribe(input, decoderState: &state)
        let timings = result.tokenTimings ?? []
        var words = buildWordTimings(from: timings)
            .map { Word(text: $0.word, start: $0.startTime, end: $0.endTime) }
        var text = result.text

        if let vocabulary, !vocabulary.terms.isEmpty, !timings.isEmpty,
           let ctcModels = await VocabBooster.shared.modelsIfAvailable(),
           let session = try? await VocabularyBoostingSession(
               vocabulary: vocabulary,
               ctcModels: ctcModels,
               thresholds: thresholds
           ) {
            if let boosted = await Self.rescoreWindows(
                timings: timings,
                audio: input,
                session: session
            ) {
                words = boosted
                text = words.map(\.text).joined(separator: " ")
            }
        }

        Self.log.info("Transcribed \(samples.count) samples into \(words.count) words in \(result.processingTime)s")
        return TranscribedWords(text: text, words: words)
    }

    /// Evaluates CTC rescoring in ~30 s word-boundary windows so long meetings only run CTC on
    /// windows that actually contain fuzzy matches (`hasCTCRescoringCandidates`).
    private static func rescoreWindows(
        timings: [TokenTiming],
        audio: [Float],
        session: VocabularyBoostingSession
    ) async -> [Word]? {
        let windowSeconds = 30.0
        let padSeconds = 0.5
        var windows: [Range<Int>] = []
        var start = 0
        while start < timings.count {
            let t0 = timings[start].startTime
            var end = start + 1
            while end < timings.count {
                let tok = timings[end].token
                let isBoundary = tok.hasPrefix("\u{2581}") || tok.hasPrefix(" ")
                if isBoundary, timings[end].startTime - t0 >= windowSeconds { break }
                end += 1
            }
            windows.append(start..<end)
            start = end
        }

        var anyModified = false
        var outWords: [Word] = []
        for range in windows {
            let slice = Array(timings[range])
            guard let first = slice.first, let last = slice.last else { continue }
            let s0 = max(0, min(audio.count, Int(((first.startTime - padSeconds) * 16_000).rounded())))
            let s1 = max(s0, min(audio.count, Int(((last.endTime + padSeconds) * 16_000).rounded())))
            let audioOrigin = Double(s0) / 16_000.0
            let localTimings = slice.map {
                TokenTiming(
                    token: $0.token,
                    tokenId: $0.tokenId,
                    startTime: max(0, $0.startTime - audioOrigin),
                    endTime: max(0, $0.endTime - audioOrigin),
                    confidence: $0.confidence
                )
            }
            var winWords = buildWordTimings(from: localTimings)
                .map { Word(text: $0.word, start: $0.startTime + audioOrigin, end: $0.endTime + audioOrigin) }
            let winText = winWords.map(\.text).joined(separator: " ")
            if s1 > s0, session.hasCTCRescoringCandidates(text: winText, tokenTimings: localTimings),
               let rescored = await session.rescore(
                   text: winText,
                   tokenTimings: localTimings,
                   audioSamples: Array(audio[s0..<s1])
               ),
               rescored.wasModified {
                let valid = rescored.replacements
                    .filter { $0.shouldReplace && $0.wordRange != nil && $0.replacementWord != nil }
                    .sorted { $0.wordRange!.lowerBound > $1.wordRange!.lowerBound }
                for r in valid {
                    guard let wr = r.wordRange, let rep = r.replacementWord,
                          wr.lowerBound >= 0, wr.upperBound <= winWords.count, !wr.isEmpty else { continue }
                    let parts = rep.split(whereSeparator: \.isWhitespace).map(String.init)
                    guard !parts.isEmpty else { continue }
                    let spanStart = winWords[wr.lowerBound].start
                    let spanEnd = max(spanStart, winWords[wr.upperBound - 1].end)
                    let step = (spanEnd - spanStart) / Double(parts.count)
                    let replaced = parts.enumerated().map { idx, part in
                        Word(
                            text: part,
                            start: spanStart + Double(idx) * step,
                            end: idx == parts.count - 1 ? spanEnd : spanStart + Double(idx + 1) * step
                        )
                    }
                    winWords.replaceSubrange(wr, with: replaced)
                    anyModified = true
                }
            }
            outWords.append(contentsOf: winWords)
        }
        return anyModified ? outWords : nil
    }
}
