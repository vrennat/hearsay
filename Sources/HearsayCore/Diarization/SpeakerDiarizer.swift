import FluidAudio
import Foundation

/// FluidAudio's offline diarizer (pyannote community-1 segmentation + VBx clustering), run on one
/// track at a time. Segment times are seconds from the track's first sample.
public actor SpeakerDiarizer {
    public static let name = "fluidaudio-offline"
    private static let log = HearsayCore.logger("diarizer")
    private var manager: OfflineDiarizerManager?
    private let config: OfflineDiarizerConfig

    public struct Output: Sendable {
        public let segments: [DiarSegment]
        public let speakerEmbeddings: [String: [Float]]
        public init(segments: [DiarSegment], speakerEmbeddings: [String: [Float]] = [:]) {
            self.segments = segments
            self.speakerEmbeddings = speakerEmbeddings
        }
    }

    /// Overrides of FluidAudio's offline defaults, for tuning (`hearsay diarize`). Nil keeps the default.
    public struct Tuning: Sendable {
        /// AHC cut distance between unit embeddings, [0, 2]; lower splits more voices (default 0.6).
        public var threshold: Double?
        /// VBx warm start: Fa weighs the acoustics (default 0.07), Fb the speaker prior (default 0.8).
        public var fa: Double?
        public var fb: Double?
        /// VBx iterations (default 20, must be > 0); 1 stays closest to the AHC clusters.
        public var vbxIterations: Int?
        /// Shortest speech an embedding is taken from (default 0.7 s).
        public var minEmbeddingSeconds: Double?
        /// Take embeddings from overlapped speech too (default false).
        public var includeOverlap = false
        public var minSpeakers: Int?
        /// When true (the call track), if VBx collapses `>= 45 s` of speech into 1 speaker (common when
        /// multiple people share one conference-room mic), run Sortformer v2.1 to rescue shared-room splits.
        public var rescueSharedRoomWithSortformer = false
        public init() {}
    }

    /// The call track's settings. Measured on Tanner's real calls: Fa 0.3 / Fb 0.2 splits multi-speaker
    /// remote feeds, `ZeroVoteReembed` rescues short `< 1 s` turns from tie-breaking to cluster 0, and
    /// `rescueSharedRoomWithSortformer` splits shared-room conference mics that collapse under PLDA.
    public static var callTuning: Tuning {
        var t = Tuning()
        t.fa = 0.3
        t.fb = 0.2
        t.rescueSharedRoomWithSortformer = true
        return t
    }

    private let rescueSharedRoom: Bool

    public init(tuning: Tuning = Tuning()) {
        var c = OfflineDiarizerConfig.default
        // Finer 1.0 s window step (vs 2.0 s default) + bounded 8-window ANE batches (~100 MB peak vs 400 MB)
        c.segmentation.stepRatio = 0.1
        c.segmentation.batchSize = 8
        c.embedding.minSegmentDurationSeconds = tuning.minEmbeddingSeconds ?? 0.7
        // Re-embed short zero-vote spans (>= 0.4 s) instead of tie-breaking them into speaker 0
        c.zeroVoteReembed = .init(enabled: true, minDurationSeconds: 0.4)
        if let v = tuning.threshold { c.clustering.threshold = v }
        if let v = tuning.fa { c.clustering.warmStartFa = v }
        if let v = tuning.fb { c.clustering.warmStartFb = v }
        if let v = tuning.vbxIterations { c.vbx.maxIterations = v }
        if tuning.includeOverlap { c.embedding.excludeOverlap = false }
        if let v = tuning.minSpeakers { c.clustering.minSpeakers = v }
        config = c
        rescueSharedRoom = tuning.rescueSharedRoomWithSortformer
    }

    public func load() async throws {
        guard manager == nil else { return }
        let m = OfflineDiarizerManager(config: config)
        try await m.prepareModels()
        manager = m
    }

    public func unload() {
        guard manager != nil else { return }
        manager = nil
        Self.log.info("Offline diarizer unloaded")
    }

    public func diarize(_ samples: [Float]) async throws -> [DiarSegment] {
        try await diarizeWithEmbeddings(samples).segments
    }

    public func diarizeWithEmbeddings(_ samples: [Float]) async throws -> Output {
        try await load()
        guard let manager else { return Output(segments: []) }
        let result = try await manager.process(audio: samples)
        let segs = result.segments.map {
            DiarSegment(slot: $0.speakerId, start: Double($0.startTimeSeconds), end: Double($0.endTimeSeconds))
        }
        let uniqueSlots = Set(segs.map(\.slot))
        var slotSpeech: [String: Double] = [:]
        for s in segs { slotSpeech[s.slot, default: 0] += max(0, s.end - s.start) }
        let totalSpeech = slotSpeech.values.reduce(0, +)
        let dominantShare = totalSpeech > 0 ? (slotSpeech.values.max() ?? 0) / totalSpeech : 1.0

        // Shared-room rescue: when >= 45 s of call speech collapses into 1 speaker — or 2 speakers
        // where one cluster swallows >= 88% of speech (e.g. 3 people sharing one room mic + 1 remote) —
        // run 16 kHz Sortformer v2.1 and adopt it if it separates strictly more substantial voices.
        if rescueSharedRoom, totalSpeech >= 45.0,
           (uniqueSlots.count <= 1 || (uniqueSlots.count == 2 && dominantShare >= 0.88)) {
            if let rescued = try? await Self.sortformerRescue(
                samples,
                minSubstantialVoices: max(2, uniqueSlots.count + 1),
                manager: manager
            ) {
                Self.log.info("Shared-room Sortformer rescue split \(uniqueSlots.count) VBx cluster(s) into \(Set(rescued.segments.map(\.slot)).count) voices")
                return rescued
            }
        }

        Self.log.info("Diarized \(samples.count) samples into \(segs.count) segments (\(uniqueSlots.count) voices)")
        return Output(segments: segs, speakerEmbeddings: result.speakerDatabase ?? [:])
    }

    /// Runs 16 kHz Sortformer v2.1 when offline VBx collapses a shared-room call track; adopts the
    /// split only when Sortformer finds at least `minSubstantialVoices` voices that each speak `>= 12 s`
    /// (and `>= 1.2%` of detected speech), and populates 256-d WeSpeaker centroids via `embedSpans`.
    private static func sortformerRescue(
        _ samples: [Float],
        minSubstantialVoices: Int,
        manager: OfflineDiarizerManager
    ) async throws -> Output? {
        let runner = try await LiveStreamDiarizer.load(variant: "sortformer")
        let chunk = 16_000
        var i = 0
        while i < samples.count {
            try runner.addAndProcess(Array(samples[i..<min(i + chunk, samples.count)]))
            i += chunk
        }
        try runner.finalizeSession()
        let raw = runner.segments(origin: 0)
        var talk: [Int: Double] = [:]
        for s in raw { talk[s.slot, default: 0] += max(0, s.end - s.start) }
        let total = talk.values.reduce(0, +)
        let substantial = talk.filter { $0.value >= 12.0 && $0.value >= total * 0.012 }
        guard substantial.count >= minSubstantialVoices else { return nil }

        let outSegs = raw.map { DiarSegment(slot: "SF\($0.slot)", start: $0.start, end: $0.end) }
        var speakerEmbeddings: [String: [Float]] = [:]
        let audioDur = Double(samples.count) / 16_000.0
        let source = ArrayAudioSampleSource(samples: samples)
        for slot in Set(raw.map(\.slot)).sorted() {
            let label = "SF\(slot)"
            let others = raw.filter { $0.slot != slot }
            let clean = raw
                .filter { s in
                    s.slot == slot && (s.end - s.start) >= 1.2 && !others.contains { $0.start < s.end && $0.end > s.start }
                }
                .sorted { ($0.end - $0.start) > ($1.end - $1.start) }
                .prefix(8)
            var spans: [Range<TimeInterval>] = []
            var acc = 0.0
            for s in clean where acc < 30.0 {
                let lo = max(0.0, min(audioDur, s.start))
                let hi = max(lo, min(audioDur, s.end))
                guard hi - lo >= 1.0 else { continue }
                spans.append(lo..<hi)
                acc += hi - lo
            }
            if !spans.isEmpty, let vecs = try? await manager.embedSpans(audioSource: source, spans: spans), !vecs.isEmpty {
                var avg = [Float](repeating: 0, count: vecs[0].count)
                for v in vecs where v.count == avg.count {
                    for k in avg.indices { avg[k] += v[k] }
                }
                let scale = 1.0 / Float(vecs.count)
                speakerEmbeddings[label] = avg.map { $0 * scale }
            }
        }
        return Output(segments: outSegs, speakerEmbeddings: speakerEmbeddings)
    }
}

/// CAM++ voice embeddings (192-d, L2-normalised) through FluidAudio. This is the only embedding
/// source for voice matching across meetings; the diarizer's 256-d WeSpeaker vectors are not
/// comparable with it.
public actor VoiceEmbedder {
    private var embedder: CampPlusEmbedder?

    public init() {}

    public func unload() {
        embedder = nil
    }

    /// CoreML CAM++ v2 enforces `[400..960_000]` samples (`0.025..60 s` at 16 kHz). Embedding in
    /// `<= 15 s` (`240_000`-sample) windows avoids hitting the 60 s ceiling and runs per-window
    /// fbank mean subtraction cleanly without smearing across spliced spans.
    public static let maxChunkSamples = 240_000
    public static let minChunkSamples = 8_000

    public func embed(_ samples: [Float]) async throws -> [Float] {
        if embedder == nil { embedder = try await CampPlusEmbedder.load() }
        let emb = embedder!
        if samples.count <= Self.maxChunkSamples {
            let padded = samples.count < 800 ? samples + [Float](repeating: 0, count: 800 - samples.count) : samples
            return try await emb.embed(audio: padded)
        }
        var sum: [Float] = []
        var i = 0
        while i < samples.count {
            let end = min(i + Self.maxChunkSamples, samples.count)
            let slice = Array(samples[i..<end])
            i = end
            guard slice.count >= Self.minChunkSamples else { continue }
            let v = try await emb.embed(audio: slice)
            let w = Float(slice.count)
            if sum.isEmpty { sum = v.map { $0 * w } }
            else { for k in sum.indices { sum[k] += v[k] * w } }
        }
        let norm = max(sum.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot(), 1e-9)
        return sum.map { $0 / norm }
    }

    public static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in a.indices { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
        guard na > 0, nb > 0 else { return -1 }
        return dot / (na * nb).squareRoot()
    }
}
