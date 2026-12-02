@preconcurrency import AVFoundation
import FluidAudio
import Foundation

/// Live transcript while recording (spec, Live transcript): streaming Parakeet per stream plus an
/// LS-EEND live diarizer per stream, with per-window echo suppression and a writer that saves
/// `live.json` / `live.md` every 2 s and on every rename. Never touches `meeting.json`.
///
/// Engines load lazily on the first buffer of each stream and stay loaded for the life of the
/// instance; `begin` resets them for the next meeting. The app uses `LiveTranscriber.shared`, so the
/// models load once per process; `LiveTranscriber()` makes an independent instance with its own
/// engines (dictation, tests, `live-sim`).
public actor LiveTranscriber {
    public static let shared = LiveTranscriber()
    public static let saveInterval: TimeInterval = 2
    public static let uiInterval: TimeInterval = 0.35
    private static let log = HearsayCore.logger("live")
    static let sampleRate = 16_000.0
    static let frameSamples = Int(sampleRate * Loudness.frameSeconds)  // 160

    // MARK: Per-stream engines and state

    final class Engines {
        let asr: StreamingUnifiedAsrManager
        let diarizer: LiveStreamDiarizer.Runner
        let clusterer: LiveVoiceClusterer
        init(asr: StreamingUnifiedAsrManager, diarizer: LiveStreamDiarizer.Runner, clusterer: LiveVoiceClusterer = LiveVoiceClusterer()) {
            self.asr = asr; self.diarizer = diarizer; self.clusterer = clusterer
        }
    }

    struct StreamState {
        /// Meeting time of the first sample fed; later buffers are placed relative to it.
        var origin: Double?
        var samplesFed = 0
        var lastClusteredSample = 0
        var samples: [Float] = []
        var words: [Word] = []
        var segments: [LiveLineBuilder.Segment] = []
        /// 10 ms dBFS curve from `origin`.
        var loudness: [Float] = []
        var pendingLoudness: [Float] = []
        var audioEnd: Double? { origin.map { $0 + Double(samplesFed) / LiveTranscriber.sampleRate } }
    }

    private var engines: [StreamKind: Engines] = [:]
    private var loading: [StreamKind: Task<Engines, Error>] = [:]
    private let turnEmbedder = PLDASpanEmbedder()
    private var streams: [StreamKind: StreamState] = [:]
    private var echo = LiveEchoTracker()
    private let echoMatcher: LiveEchoMatcher
    private let now: @Sendable () -> Date

    private var meetingID: String?
    private var store: MeetingStore?
    private var glossary = Glossary(entries: [])
    private var speakerNames: [String: String] = [:]
    private var inferredNames: [String: String] = [:]
    private var autoName = LiveAutoNameContext()
    private var lastDiagnostic: Date?
    private var lastSave: Date?
    private var lastUIEmit: Date?
    private var dirty = false
    private var onLines: (@Sendable ([LiveLine]) -> Void)?
    private var onInferredNames: (@Sendable ([String: String]) -> Void)?

    /// Streaming diarizer per stream (`sortformer`, `sortformer-efficient`, `nemotron-fast32`, `nemotron-low`,
    /// or LS-EEND `dihard3`/`ami`/`callhome`/`dihard2`), layered with `LiveVoiceClusterer` (`CAM++ v2` turn
    /// embeddings) so sequential non-overlapping speakers and >4-person calls separate cleanly live.
    public var diarizerVariant: [StreamKind: String] = [.mic: "sortformer", .system: "sortformer"]
    public var enableVoiceClustering = true

    public init(echoMatcher: @escaping LiveEchoMatcher = LiveEcho.match,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.echoMatcher = echoMatcher
        self.now = now
    }

    public func setDiarizerVariant(_ name: String, for kind: StreamKind) { diarizerVariant[kind] = name }

    // MARK: Session

    /// Starts a new live transcript for `meetingID` in `store` (nil store: nothing is written).
    /// Keeps loaded engines, clears everything else.
    public func begin(meetingID: String?, store: MeetingStore?,
                      autoName: LiveAutoNameContext = .init(),
                      onLines: (@Sendable ([LiveLine]) -> Void)? = nil,
                      onInferredNames: (@Sendable ([String: String]) -> Void)? = nil) async {
        for e in engines.values {
            try? await e.asr.reset()
            e.diarizer.reset()
            e.clusterer.reset()
        }
        self.meetingID = meetingID; self.store = store; self.autoName = autoName
        self.glossary = store.map { Glossary.load(root: $0.root) } ?? Glossary(entries: [])
        self.onLines = onLines; self.onInferredNames = onInferredNames
        streams = [:]; echo = LiveEchoTracker(); speakerNames = [:]; inferredNames = [:]
        lastDiagnostic = nil; lastSave = nil; lastUIEmit = nil; dirty = false
    }

    /// Releases loaded streaming ASR, Sortformer, and PLDA models when Hearsay is idle.
    public func unload() async {
        for t in loading.values { t.cancel() }
        loading.removeAll()
        engines.removeAll()
        await turnEmbedder.unload()
        Self.log.info("Live engines unloaded")
    }

    /// Loads both streams' engines now instead of on the first buffer.
    public func preload() async throws {
        _ = try await engine(.mic)
        _ = try await engine(.system)
    }

    /// Appends 16 kHz mono samples whose first sample is at `offset` seconds of meeting time.
    /// A gap since the previous buffer is filled with silence so timings stay on the meeting clock.
    public func append(_ samples: [Float], at offset: Double, stream: StreamKind) async throws {
        guard !samples.isEmpty else { return }
        let e = try await engine(stream)
        var st = streams[stream] ?? StreamState()
        var input = samples
        if st.origin == nil { st.origin = offset }
        if let end = st.audioEnd {
            let gap = Int(((offset - end) * Self.sampleRate).rounded())
            if gap > 0 { input = [Float](repeating: 0, count: gap) + input }
        }
        let origin = st.origin!

        // Loudness for the echo filter, in whole 10 ms frames.
        st.pendingLoudness += input
        let frames = st.pendingLoudness.count / Self.frameSamples
        if frames > 0 {
            let n = frames * Self.frameSamples
            st.loudness += Loudness.curve(Array(st.pendingLoudness[0..<n]))
            st.pendingLoudness.removeFirst(n)
        }

        // Streaming Parakeet. Word times are seconds from the stream's first sample.
        try await e.asr.appendAudio(Self.pcmBuffer(input))
        try await e.asr.processBufferedAudio()
        Self.appendTokens(await e.asr.consumeTokenTimings(), origin: origin, to: &st.words)

        // Streaming diarizer + online PLDA turn sub-clustering run inside this actor.
        st.samples += input
        st.samplesFed += input.count
        try e.diarizer.addAndProcess(input)
        let rawSegments = e.diarizer.segments(origin: origin)
        if enableVoiceClustering {
            if st.samples.count - st.lastClusteredSample >= Int(Self.sampleRate * 2.0) {
                let settled = max(0, st.samples.count - Int(Self.sampleRate * 1.0))
                st.segments = await e.clusterer.refine(
                    rawSegments: rawSegments,
                    streamSamples: st.samples,
                    origin: origin,
                    settledBeforeSample: settled,
                    stream: stream,
                    embedder: turnEmbedder
                )
                st.lastClusteredSample = st.samples.count
                refreshInferredNames()
            } else {
                st.segments = e.clusterer.project(
                    rawSegments: rawSegments,
                    streamSamples: st.samples,
                    origin: origin,
                    stream: stream
                )
            }
        } else {
            st.segments = rawSegments
        }

        streams[stream] = st
        applyEcho()
        dirty = true
        try saveIfDue()
    }

    /// Flushes both streams and saves. The engines stay loaded for the next `begin`.
    @discardableResult
    public func finish() async throws -> LiveTranscript {
        for (kind, e) in engines {
            guard var st = streams[kind], let origin = st.origin else { continue }
            _ = try await e.asr.finish()
            Self.appendTokens(await e.asr.consumeTokenTimings(), origin: origin, to: &st.words)
            try? e.diarizer.finalizeSession()
            let rawSegments = e.diarizer.segments(origin: origin)
            if enableVoiceClustering {
                st.segments = await e.clusterer.refine(
                    rawSegments: rawSegments,
                    streamSamples: st.samples,
                    origin: origin,
                    settledBeforeSample: st.samples.count,
                    stream: kind,
                    embedder: turnEmbedder
                )
            } else {
                st.segments = rawSegments
            }
            st.samples = []
            streams[kind] = st
        }
        refreshInferredNames()
        dirty = true
        try save()
        return snapshot()
    }

    // MARK: Names

    /// Names a live speaker (nil or empty clears it) and saves immediately.
    public func renameSpeaker(_ id: String, to name: String?) throws {
        guard !LiveLineBuilder.isUncertain(id) else { return }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        speakerNames[id] = trimmed.isEmpty ? nil : trimmed
        refreshInferredNames()
        dirty = true
        try save()
    }

    public var names: [String: String] { speakerNames }

    private func refreshInferredNames() {
        guard !autoName.isEmpty else {
            inferredNames = [:]
            return
        }
        var clusters: [StreamKind: [(outputSlot: Int, totalSeconds: Double, rho: [Float])]] = [:]
        for (kind, e) in engines {
            clusters[kind] = e.clusterer.activeClusterRhos(stream: kind)
        }
        inferredNames = KnownVoices.matchLive(clusters: clusters, typedNames: speakerNames, context: autoName)
    }

    // MARK: Output

    public func snapshot() -> LiveTranscript {
        var lines: [LiveLine] = []
        let kept = echoFiltered()
        for (kind, st) in streams {
            var built = LiveLineBuilder.lines(stream: kind, words: kept[kind] ?? [], segments: st.segments)
            if !glossary.entries.isEmpty {
                for i in built.indices { built[i].text = glossary.apply(built[i].text) }
            }
            lines += built
        }
        lines.sort { $0.start != $1.start ? $0.start < $1.start : $0.speaker < $1.speaker }
        return LiveTranscript(updatedAt: now(), speakerNames: speakerNames, inferredNames: inferredNames, lines: lines)
    }

    /// Live speakers seen so far (ids sorted), for the Live window's rename list.
    public func speakers() -> [String] { Array(Set(snapshot().lines.map(\.speaker))).sorted() }

    private func saveIfDue() throws {
        guard dirty else { return }
        let t = now()
        let saveDue = lastSave.map { t.timeIntervalSince($0) >= Self.saveInterval } ?? true
        if saveDue {
            try save()
            return
        }
        let uiDue = lastUIEmit.map { t.timeIntervalSince($0) >= Self.uiInterval } ?? true
        if uiDue, onLines != nil || onInferredNames != nil {
            let snap = snapshot()
            onInferredNames?(snap.inferredNames)
            onLines?(snap.lines)
            lastUIEmit = t
        }
    }

    private func save() throws {
        guard dirty else { return }
        let t = now()
        let live = snapshot()
        if lastDiagnostic == nil || t.timeIntervalSince(lastDiagnostic!) >= 30 {
            let kept = echoFiltered()
            for (kind, state) in streams {
                HSLog("live-assignment").info("stream=\(kind.rawValue) " + LiveLineBuilder.diagnostics(words: kept[kind] ?? [], segments: state.segments))
            }
            lastDiagnostic = t
        }
        onInferredNames?(live.inferredNames)
        onLines?(live.lines)
        if let store, let meetingID { try store.saveLive(live, id: meetingID) }
        lastSave = t; lastUIEmit = t; dirty = false
    }

    // MARK: Echo

    private func applyEcho() {
        let s = streams
        echo.advance(micAudioEnd: s[.mic]?.audioEnd, systemAudioEnd: s[.system]?.audioEnd, matcher: echoMatcher) {
            Self.curve(s[$0], from: $1, to: $2)
        }
    }

    /// Words left after the echo filter's decisions so far.
    func echoFiltered() -> [StreamKind: [Word]] {
        var words = streams.mapValues(\.words)
        if let mic = words[.mic], let sys = words[.system] {
            (words[.mic], words[.system]) = echo.filter(mic: mic, sys: sys)
        }
        return words
    }

    /// The stream's dBFS curve over meeting time [from, to); silence where the stream had no audio.
    static func curve(_ st: StreamState?, from: Double, to: Double) -> [Float] {
        let count = Int(((to - from) * 100).rounded())
        guard let st, let origin = st.origin else { return [Float](repeating: Loudness.floorDBFS, count: count) }
        let first = Int(((from - origin) * 100).rounded())
        return (0..<count).map { i in
            let j = first + i
            return j >= 0 && j < st.loudness.count ? st.loudness[j] : Loudness.floorDBFS
        }
    }

    // MARK: Engines

    private func engine(_ kind: StreamKind) async throws -> Engines {
        if let e = engines[kind] { return e }
        if let t = loading[kind] { return try await t.value }
        let requestedVariant = diarizerVariant[kind]
        let t = Task { () throws -> Engines in
            let start = Date()
            // 1120 ms tier: per FluidAudio's doc, lower latency and better WER than the 2080 ms default.
            let asr = StreamingUnifiedAsrManager(config: UnifiedConfig(leftFrames: 70, chunkFrames: 7, rightFrames: 7))
            try await asr.loadModels()
            let diarizer = try await LiveStreamDiarizer.load(variant: requestedVariant)
            HSLog("live").info("Live diarizer for \(kind.rawValue): \(diarizer.name)")
            Self.log.info("Live engines for \(kind.rawValue, privacy: .public) loaded in \(Date().timeIntervalSince(start))s")
            return Engines(asr: asr, diarizer: diarizer)
        }
        loading[kind] = t
        do {
            let e = try await t.value
            engines[kind] = e
            loading[kind] = nil
            return e
        } catch {
            loading[kind] = nil
            throw error
        }
    }

    static func appendTokens(_ timings: [TokenTiming], origin: Double, to words: inout [Word]) {
        LiveLineBuilder.appendTokens(timings.map { ($0.token, origin + $0.startTime, origin + $0.endTime) }, to: &words)
    }

    static func pcmBuffer(_ samples: [Float]) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in buf.floatChannelData![0].update(from: src.baseAddress!, count: samples.count) }
        return buf
    }
}
