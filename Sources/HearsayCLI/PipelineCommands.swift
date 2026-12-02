import ArgumentParser
import Foundation
import HearsayCore

struct ProcessCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "process",abstract: "Run the post-call pipeline on a meeting folder.")
    @Argument(help: "Meeting id (folder name).") var id: String
    @Flag(inversion: .prefixedNo, help: "Write cleanup.json (fillers and repeats removed).") var cleanup = true
    @Flag(inversion: .prefixedNo, help: "Re-encode tracks to AAC .m4a afterwards.") var compress = true
    @Flag(inversion: .prefixedNo, help: "Encrypt the audio afterwards (key in the login Keychain).") var encrypt = true
    @Option(help: "Your name, when meeting.json has no `me`; enables the voiceprint and 1:1 rules.") var me: String?
    @OptionGroup var root: RootOption

    mutating func run() async throws {
        let store = root.store
        try await ProcessPipeline.process(meetingID: id, store: store,
                                          options: ProcessOptions(cleanup: cleanup, userName: me, compress: compress, encryptAudio: encrypt))
        print(store.folder(id).appendingPathComponent("transcript.md").path)
    }
}

struct CleanupCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cleanup",abstract: "Write cleanup.json (fillers and repeated words removed) and re-render.")
    @Argument(help: "Meeting id (folder name).") var id: String
    @OptionGroup var root: RootOption

    mutating func run() throws {
        let store = root.store
        guard let t = try store.loadTranscript(id) else { throw ValidationError("\(id) has no transcript.json yet") }
        try store.saveCleanup(TextCleaner.cleanup(for: t), id: id)
        try IndexRenderer.reindex(store: store)
        print(store.folder(id).appendingPathComponent("transcript.md").path)
    }
}

struct CompressCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "compress",abstract: "Re-encode a meeting's non-.m4a tracks to AAC .m4a and delete the originals.")
    @Argument(help: "Meeting id (folder name).") var id: String
    @Flag(inversion: .prefixedNo, help: "Write the result as .m4a.enc (an encrypted source always stays encrypted).") var encrypt = true
    @OptionGroup var root: RootOption

    mutating func run() async throws {
        let n = try await AudioCompressor.compressMeeting(id, store: root.plainStore, encrypt: encrypt)
        print("Compressed \(n) stream(s)")
    }
}

struct RenameCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rename",abstract: "Name a speaker (empty name clears it) and re-render.")
    @Argument(help: "Meeting id (folder name).") var id: String
    @Argument(help: "Speaker id, e.g. mic-1 or sys-2.") var speaker: String
    @Argument(help: "Name.") var name: String
    @OptionGroup var root: RootOption

    mutating func run() throws {
        let n = try MeetingEdits.rename(id: id, speaker: speaker, name: name, store: root.store)
        print("\(speaker)\t\(n.isEmpty ? "-" : n)")
    }
}

struct DiarizeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "diarize",
        abstract: "Re-run the diarizer on a meeting's audio at several clustering thresholds and print the voices found. Writes nothing.",
        discussion: "Lower thresholds split more voices (default 0.6). Use it to tune diarization on a real recording.")
    @Argument(help: "Meeting id (folder name).") var id: String
    @Option(help: "Stream: mic or system.") var stream: String = "system"
    @Option(parsing: .upToNextOption, help: "Thresholds to try.") var thresholds: [Double] = [0.6, 0.5, 0.45, 0.4, 0.35, 0.3]
    @Option(help: "Also require at least this many voices.") var minSpeakers: Int?
    @Option(help: "VBx Fa (default 0.07; higher trusts the acoustics more).") var fa: Double?
    @Option(help: "VBx Fb (default 0.8; lower allows more speakers).") var fb: Double?
    @Option(help: "VBx iterations (default 20; 1 stays closest to the first clustering).") var vbxIterations: Int?
    @Option(help: "Shortest speech an embedding is taken from, seconds (default 1.0).") var minEmbeddingSeconds: Double?
    @Flag(help: "Take embeddings from overlapped speech too.") var includeOverlap = false
    @Option(parsing: .upToNextOption, help: "Instead of offline VBx, stream through these live diarizer variants (e.g. nemotron-low nemotron-fast32 sortformer dihard3).") var live: [String] = []
    @Flag(help: "Also compute pairwise CAM++ v2 cosine similarity across detected voices.") var cosines = false
    @OptionGroup var root: RootOption

    mutating func run() async throws {
        let store = root.store
        let m = try store.loadMeeting(id)
        guard let kind = StreamKind(rawValue: stream), let track = try Track.load(m, store: store).first(where: { $0.kind == kind }) else {
            throw ValidationError("No \(stream) audio in \(id)")
        }
        print("\(stream): \(Int(Double(track.samples.count) / AudioLoader.sampleRate)) s")
        let camEmbedder = cosines ? VoiceEmbedder() : nil
        let pldaEmbedder = live.contains(where: { $0.hasSuffix("+plda") || $0.hasSuffix("+cam") }) ? PLDASpanEmbedder() : nil
        if !live.isEmpty {
            let chunk = 8_000  // 500 ms chunks matching LiveFeed
            for v in live {
                let useClusterer = v.hasSuffix("+plda") || v.hasSuffix("+cam")
                let baseVariant = v.hasSuffix("+plda") ? String(v.dropLast(5)) : (v.hasSuffix("+cam") ? String(v.dropLast(4)) : v)
                let t0 = Date()
                let runner = try await LiveStreamDiarizer.load(variant: baseVariant)
                let clusterer = useClusterer ? LiveVoiceClusterer() : nil
                var i = 0
                while i < track.samples.count {
                    let end = min(i + chunk, track.samples.count)
                    try runner.addAndProcess(Array(track.samples[i..<end]))
                    if let clusterer, let pldaEmbedder, (end / chunk) % 16 == 0 {
                        _ = await clusterer.refine(
                            rawSegments: runner.segments(origin: 0),
                            streamSamples: track.samples,
                            availableSamples: end,
                            origin: 0,
                            settledBeforeSample: max(0, end - 16_000),
                            stream: kind,
                            embedder: pldaEmbedder
                        )
                    }
                    i = end
                }
                try runner.finalizeSession()
                var segs = runner.segments(origin: 0)
                if let clusterer, let pldaEmbedder {
                    segs = await clusterer.refine(
                        rawSegments: segs,
                        streamSamples: track.samples,
                        origin: 0,
                        settledBeforeSample: track.samples.count,
                        stream: kind,
                        embedder: pldaEmbedder
                    )
                }
                var talk: [Int: Double] = [:]
                for s in segs { talk[s.slot, default: 0] += s.end - s.start }
                let ranked = talk.sorted { $0.value > $1.value }
                let voices = ranked.map { "S\($0.key):\(Int($0.value))s" }.joined(separator: " ")
                let wall = String(format: "%.2fs", Date().timeIntervalSince(t0))
                print("live \(runner.name)\(useClusterer ? "+plda" : "") (\(wall))\t\(talk.count) voices\t\(segs.count) segs\t\(voices)")
                if let diag = clusterer?.clusterDiagnostics(), !diag.isEmpty {
                    print("  plda llrs: " + diag)
                }
                if cosines, let camEmbedder, ranked.count >= 2 {
                    try await Self.printCosines(ranked.prefix(6).map { "S\($0.key)" }, segments: segs.map { DiarSegment(slot: "S\($0.slot)", start: $0.start, end: $0.end) }, samples: track.samples, embedder: camEmbedder)
                }
            }
            return
        }
        for t in thresholds {
            var tuning = SpeakerDiarizer.Tuning()
            if stream == "system" { tuning = SpeakerDiarizer.callTuning }
            tuning.threshold = t
            if let minSpeakers { tuning.minSpeakers = minSpeakers }
            if let fa { tuning.fa = fa }
            if let fb { tuning.fb = fb }
            if let vbxIterations { tuning.vbxIterations = vbxIterations }
            if let minEmbeddingSeconds { tuning.minEmbeddingSeconds = minEmbeddingSeconds }
            if includeOverlap { tuning.includeOverlap = true }
            let segs = try await SpeakerDiarizer(tuning: tuning).diarize(track.samples)
            var talk: [String: Double] = [:]
            for s in segs { talk[s.slot, default: 0] += s.end - s.start }
            let ranked = talk.sorted { $0.value > $1.value }
            let voices = ranked.map { "\($0.key):\(Int($0.value))s" }.joined(separator: " ")
            print("threshold \(t)\t\(talk.count) voices\t\(segs.count) segments\t\(voices)")
            if let camEmbedder, ranked.count >= 2 {
                try await Self.printCosines(ranked.prefix(6).map(\.key), segments: segs, samples: track.samples, embedder: camEmbedder)
            }
        }
    }

    private static func printCosines(_ slots: [String], segments: [DiarSegment], samples: [Float], embedder: VoiceEmbedder) async throws {
        var vectors: [(String, [Float])] = []
        for slot in slots {
            let mine = segments.filter { $0.slot == slot && $0.end - $0.start >= 1.5 }.sorted { ($0.end - $0.start) > ($1.end - $1.start) }
            var audio: [Float] = []
            for s in mine where Double(audio.count) / 16_000 < 30 {
                let a = max(0, min(samples.count, Int(s.start * 16_000)))
                let b = max(a, min(samples.count, Int(s.end * 16_000)))
                audio += samples[a..<b]
            }
            guard Double(audio.count) / 16_000 >= 2.0 else { continue }
            vectors.append((slot, try await embedder.embed(audio)))
        }
        var pairs: [String] = []
        for i in vectors.indices {
            for j in (i + 1)..<vectors.count {
                pairs.append(String(format: "%@/%@=%.2f", vectors[i].0, vectors[j].0, VoiceEmbedder.cosine(vectors[i].1, vectors[j].1)))
            }
        }
        if !pairs.isEmpty { print("  cam++ cosines: " + pairs.joined(separator: " ")) }
    }
}

struct NamesCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "names",
        abstract: "List guessed and unconfirmed names by person; --confirm NAME confirms that person everywhere.",
        discussion: "Only confirmed names help recognise voices in other meetings.")
    @Option(help: "Confirm every unconfirmed use of this name.") var confirm: String?
    @Option(help: "Your name, left out of the list (default: none).") var me: String?
    @OptionGroup var root: RootOption

    mutating func run() throws {
        let store = root.store
        let people = NameReview.pending(store: store, me: me)
        if let confirm {
            guard let p = people.first(where: { $0.name.caseInsensitiveCompare(confirm) == .orderedSame }) else {
                throw ValidationError("No unconfirmed name \(confirm)")
            }
            print("Confirmed \(try NameReview.confirm(p.entries, name: p.name, store: store)) uses of \(p.name)")
            return
        }
        if people.isEmpty { print("No names to confirm."); return }
        for p in people { print("\(p.name)\t\(p.entries.count) meeting\(p.entries.count == 1 ? "" : "s")") }
    }
}

struct TitleCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "title",
        abstract: "Set a meeting's title, or ask the on-device model for one. The folder name is unchanged.",
        discussion: """
            hearsay title <id> <title>   set it by hand (never retitled afterwards)
            hearsay title <id> --suggest print the model's proposal, write nothing
            hearsay title <id> --apply   write the model's proposal
            """)
    @Argument(help: "Meeting id (folder name).") var id: String
    @Argument(help: "Title. Omit with --suggest or --apply.") var title: String?
    @Flag(help: "Print the on-device model's proposed title without writing it.") var suggest = false
    @Flag(help: "Write the on-device model's proposed title.") var apply = false
    @OptionGroup var root: RootOption

    func validate() throws {
        if suggest && apply { throw ValidationError("Use --suggest or --apply, not both.") }
        if (suggest || apply) == (title != nil) { throw ValidationError("Give a title, or --suggest / --apply.") }
    }

    mutating func run() async throws {
        let store = root.store
        if let title {
            print(try MeetingEdits.setTitle(id: id, title: title, store: store))
            return
        }
        let meeting = try store.loadMeeting(id)
        guard let transcript = try store.loadTranscript(id) else { throw ValidationError("\(id) has no transcript.json yet") }
        let cleanup = (try? store.loadCleanup(id)) ?? nil
        let start = Date()
        let outcome = await TitleGenerator.suggest(meeting: meeting, transcript: transcript, cleanup: cleanup)
        let seconds = String(format: "%.2f", Date().timeIntervalSince(start))
        HSLog("cli").info("title \(id) --\(apply ? "apply" : "suggest"): \(outcome.source.rawValue) in \(seconds) s")
        guard outcome.source == .generated else {
            print("No title proposed: \(outcome.reason ?? "unknown"). Current title: \(meeting.title)")
            throw ExitCode.failure
        }
        if apply { print(try MeetingEdits.applyGeneratedTitle(id: id, title: outcome.title, store: store)) }
        else { print(outcome.title) }
        FileHandle.standardError.write(Data("\(seconds) s, availability \(OnDeviceTitleModel.availabilityDescription)\n".utf8))
    }
}

struct VoicesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "voices",
        abstract: "Backfill voice embeddings and inferred names without re-transcribing. Lists the plan; --apply writes it.")
    @Argument(help: "Meeting ids (default: every meeting).") var ids: [String] = []
    @Flag(help: "Write transcript.json voices and meeting.json names.") var apply = false
    @Option(help: "Your name, when meeting.json has no `me`.") var me: String?
    @OptionGroup var root: RootOption

    mutating func run() async throws {
        for r in try await VoiceBackfill.run(store: root.store, ids: ids, userName: me, apply: apply) {
            let changed = r.previousName == r.name ? "" : "\t(was \(r.previousName ?? "-"))"
            print("\(r.meetingID)\t\(r.speaker)\t\(r.label)\t\(r.name ?? "-")\(changed)\t\(r.voice)")
        }
    }
}
