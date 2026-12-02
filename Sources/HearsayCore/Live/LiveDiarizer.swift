import FluidAudio
import Foundation

/// Unified streaming diarizer wrapper for `LiveTranscriber` (`Sortformer v2.1`, `Nemotron3`, and `LS-EEND`).
///
/// Always called from inside `LiveTranscriber`'s actor executor. Replaces pure digital zeros (`0.0`) with
/// a `-68 dBFS` deterministic TPDF room-tone floor before feeding mel frontends so silent call/mic stretches
/// never clamp log-mel filterbanks at `1e-10` or drift LS-EEND's cumulative mean normalization.
public enum LiveStreamDiarizer {
    /// Tuned segment post-processing: slight hysteresis (`0.45` onset / `0.35` offset) and 1-frame (`80 ms`)
    /// onset/offset pads + micro-gap bridge so word-initial plosives and trailing consonants stay covered
    /// without gluing `200–400 ms` conversational speaker handoffs into a single segment.
    static func timelineConfig(numSpeakers: Int, frameDurationSeconds: Float) -> DiarizerTimelineConfig {
        DiarizerTimelineConfig(
            numSpeakers: numSpeakers,
            frameDurationSeconds: frameDurationSeconds,
            onsetThreshold: 0.45,
            offsetThreshold: 0.35,
            onsetPadSeconds: 0.08,
            offsetPadSeconds: 0.08,
            minDurationOn: 0.10,
            minDurationOff: 0.08
        )
    }

    /// Deterministic `-68 dBFS` (`~4e-4` peak) triangular dither applied only to near-zero digital silence
    /// stretches so log-mel / CMN frontends stay on a realistic room-noise floor instead of `-100 dB` clamp.
    static func ditherDigitalSilence(_ samples: [Float], state: inout UInt64) -> [Float] {
        var out = samples
        let scale: Float = 0.0002
        for i in out.indices where abs(out[i]) < 1e-6 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let a = Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max)
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let b = Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max)
            out[i] = (a + b) * scale
        }
        return out
    }

    public final class Runner {
        enum Backend {
            case nemotron(Nemotron3Diarizer, DiarizerTimeline)
            case sortformer(SortformerDiarizer)
            case lseend(LSEENDDiarizer)
        }

        public let name: String
        private var backend: Backend
        private var rngState: UInt64 = 0x9E37_79B9_7F4A_7C15

        init(name: String, backend: Backend) {
            self.name = name
            self.backend = backend
        }

        public func reset() {
            rngState = 0x9E37_79B9_7F4A_7C15
            switch backend {
            case .nemotron(let d, let tl):
                d.reset()
                tl.reset(keepingSpeakers: false)
            case .sortformer(let d):
                d.reset()
            case .lseend(let d):
                d.reset()
            }
        }

        public func addAndProcess(_ rawSamples16k: [Float]) throws {
            guard !rawSamples16k.isEmpty else { return }
            let conditioned = LiveStreamDiarizer.ditherDigitalSilence(rawSamples16k, state: &rngState)
            switch backend {
            case .nemotron(let d, let tl):
                d.appendAudio(conditioned)
                for chunk in try d.processBufferedAudio() where chunk.frameCount > 0 {
                    _ = try tl.addPredictions(finalizedPredictions: chunk.probabilities, tentativePredictions: [])
                }
            case .sortformer(let d):
                try d.addAudio(conditioned, sourceSampleRate: nil)
                _ = try d.process()
            case .lseend(let d):
                try d.addAudio(conditioned, sourceSampleRate: LiveTranscriber.sampleRate)
                _ = try d.process()
            }
        }

        public func finalizeSession() throws {
            switch backend {
            case .nemotron(let d, let tl):
                for chunk in try d.finishStream() where chunk.frameCount > 0 {
                    _ = try tl.addPredictions(finalizedPredictions: chunk.probabilities, tentativePredictions: [])
                }
                tl.finalize()
            case .sortformer(let d):
                _ = try d.finalizeSession()
            case .lseend(let d):
                _ = try d.finalizeSession()
            }
        }

        public func segments(origin: Double) -> [LiveLineBuilder.Segment] {
            let timeline: DiarizerTimeline
            switch backend {
            case .nemotron(_, let tl): timeline = tl
            case .sortformer(let d): timeline = d.timeline
            case .lseend(let d): timeline = d.timeline
            }
            return timeline.speakers.values.flatMap { sp in
                (sp.finalizedSegments + sp.tentativeSegments).map {
                    LiveLineBuilder.Segment(
                        slot: $0.speakerIndex,
                        start: origin + Double($0.startTime),
                        end: origin + Double($0.endTime)
                    )
                }
            }
        }
    }

    /// Loads the requested live diarizer (`sortformer`, `sortformer-efficient`, `nemotron-low`,
    /// `nemotron-fast`, `nemotron-fast32`, or LS-EEND `dihard3`/`ami`/`callhome`/`dihard2`),
    /// falling back to cached LS-EEND `ami` if a network download fails.
    public static func load(variant raw: String?) async throws -> Runner {
        let key = (raw ?? "sortformer").lowercased()
        do {
            if key.hasPrefix("nemotron") {
                let presetName: String
                switch key {
                case "nemotron", "nemotron-low": presetName = "low"
                case "nemotron-fast": presetName = "fast"
                case "nemotron-fast32": presetName = "fast32"
                case "nemotron-fast128": presetName = "fast128"
                case "nemotron-offline": presetName = "offline"
                default: presetName = String(key.dropFirst("nemotron-".count))
                }
                let cfg = Nemotron3Config.preset(named: presetName) ?? .low
                let models = try await Nemotron3Models.loadFromHuggingFace(config: cfg)
                let diarizer = Nemotron3Diarizer(config: cfg, models: models)
                let tl = DiarizerTimeline(config: timelineConfig(numSpeakers: cfg.numSpeakers, frameDurationSeconds: cfg.outputFrameSeconds))
                return Runner(name: "nemotron-\(presetName)", backend: .nemotron(diarizer, tl))
            }
            if key == "sortformer" || key == "sortformer-fast" || key == "sortformer-efficient" {
                let cfg: SortformerConfig = key == "sortformer-efficient" ? .efficientV2_1 : .default
                let models = try await SortformerModels.loadFromHuggingFace(config: cfg)
                let tlCfg = timelineConfig(numSpeakers: cfg.numSpeakers, frameDurationSeconds: Float(cfg.frameDurationSeconds))
                let diarizer = SortformerDiarizer(config: cfg, timelineConfig: tlCfg)
                diarizer.initialize(models: models)
                return Runner(name: key, backend: .sortformer(diarizer))
            }
            return try await loadLSEEND(key)
        } catch where key != "ami" {
            HSLog("live").error("Live diarizer \(key) failed (\(error)); falling back to LS-EEND ami")
            return try await loadLSEEND("ami")
        }
    }

    private static func loadLSEEND(_ name: String) async throws -> Runner {
        let v: ModelNames.LSEEND.Variant
        switch name {
        case "callhome": v = .callhome
        case "dihard2": v = .dihard2
        case "dihard3": v = .dihard3
        default: v = .ami
        }
        let tlCfg = timelineConfig(numSpeakers: 10, frameDurationSeconds: 0.1)
        let d = LSEENDDiarizer(timelineConfig: tlCfg)
        try await d.initialize(variant: v, stepSize: .step100ms, computeUnits: .cpuOnly)
        return Runner(name: "lseend-\(v)", backend: .lseend(d))
    }
}
