import Foundation

/// Context snapshotted at recording start so `LiveTranscriber` can recognise your voiceprint and
/// previously confirmed speakers live without touching disk on every save.
public struct LiveAutoNameContext: Sendable, Equatable {
    public var myFirstName: String?
    public var voiceprintPlda: [[Float]]
    public var knownSamples: [KnownVoices.Sample]

    public init(myFirstName: String? = nil, voiceprintPlda: [[Float]] = [], knownSamples: [KnownVoices.Sample] = []) {
        self.myFirstName = myFirstName
        self.voiceprintPlda = voiceprintPlda
        self.knownSamples = knownSamples
    }

    public var isEmpty: Bool { voiceprintPlda.isEmpty && knownSamples.isEmpty }
}

/// People you have named before, recognised by voice in a new meeting. Every speaker with a voice and
/// a typed name in another meeting is a sample for that name on that stream (a call codec changes a
/// voice, so room samples only match room voices and call samples call voices).
public enum KnownVoices {
    /// Legacy CAM++ cosine threshold (0.65) and margin (0.15).
    public static let threshold: Float = 0.65
    public static let margin: Float = 0.15
    /// Channel-whitened 128-d PLDA `rho` threshold and margin: strips shared Zoom/WebRTC codec channel
    /// where raw CAM++ scored 0.75-0.88 across distinct male call voices.
    public static let pldaThreshold: Float = 0.58
    public static let pldaMargin: Float = 0.12
    /// Guard when a 0.2.0 speaker (`pldaRho != nil`) is compared against an un-backfilled legacy `.system`
    /// CAM++ sample (`pldaRho == nil`), preventing shared-codec false matches before `hearsay voices --apply`.
    public static let legacySystemCamThreshold: Float = 0.88
    /// Minimum clean speech seconds in a live voice cluster before proposing a provisional live name.
    public static let minLiveSeconds: Double = 6.0

    public struct Sample: Sendable, Equatable {
        public var name: String
        public var stream: StreamKind
        public var voice: [Float]
        /// The meeting it came from, so one snapshot can serve every meeting of a backfill run.
        public var meetingID: String
        public var pldaRho: [Float]?
        public init(name: String, stream: StreamKind, voice: [Float], meetingID: String = "", pldaRho: [Float]? = nil) {
            self.name = name; self.stream = stream; self.voice = voice; self.meetingID = meetingID; self.pldaRho = pldaRho
        }
    }

    /// A name needs samples from at least this many meetings: one mislabelled sample cannot name anyone.
    public static let minSamples = 2

    /// One sample per speaker you named (typed, live or after) with a voice, in every other meeting.
    /// Guessed and unconfirmed old names (`Meeting.nameIsConfirmed`) are skipped so a wrong guess cannot spread.
    public static func samples(store: MeetingStore, excluding id: String? = nil) -> [Sample] {
        store.listMeetingIDs().filter { $0 != id }.flatMap { other -> [Sample] in
            guard let m = try? store.loadMeeting(other), let t = try? store.loadTranscript(other) else { return [] }
            return t.speakers.compactMap { s in
                guard s.voice != nil || s.pldaRho != nil, m.nameIsConfirmed(s.id),
                      let n = m.speakerNames[s.id]?.trimmingCharacters(in: .whitespaces), !n.isEmpty else { return nil }
                return Sample(name: n, stream: s.stream, voice: s.voice ?? [], meetingID: other, pldaRho: s.pldaRho)
            }
        }
    }

    /// Speaker id to name for `eligible` speakers whose voice clearly matches one known name. All of
    /// `speakers` take part in the ambiguity check: a name is withheld when any other voice in the
    /// meeting on the same stream scores within `margin` of the best, whether or not it is eligible.
    /// `taken` are names already used in this meeting, compared by first name.
    public static func match(speakers: [Speaker], samples: [Sample], taken: Set<String>, eligible: Set<String>? = nil) -> [String: String] {
        let takenKeys = Set(taken.map { Naming.firstName($0).lowercased() })
        var spelling: [String: [String: Int]] = [:]
        for s in samples { spelling[s.name.lowercased(), default: [:]][s.name, default: 0] += 1 }

        struct CandidateScore {
            let value: Float
            let usesPLDA: Bool
        }

        // Per speaker -> name key -> best score, preferring PLDA when at least `minSamples` PLDA vectors exist.
        var scores: [String: [String: CandidateScore]] = [:]
        for sp in speakers {
            let spRho = sp.pldaRho.flatMap { $0.isEmpty ? nil : $0 }
            let spCam = sp.voice.flatMap { $0.isEmpty ? nil : $0 }
            guard spRho != nil || spCam != nil else { continue }

            var pldaByName: [String: [Float]] = [:]
            var camByName: [String: [Float]] = [:]
            for s in samples where s.stream == sp.stream {
                let key = s.name.lowercased()
                if let r1 = spRho, let r2 = s.pldaRho, !r2.isEmpty {
                    pldaByName[key, default: []].append(VoiceEmbedder.cosine(r1, r2))
                }
                if let v1 = spCam, !s.voice.isEmpty {
                    camByName[key, default: []].append(VoiceEmbedder.cosine(v1, s.voice))
                }
            }
            var merged: [String: CandidateScore] = [:]
            let allNames = Set(pldaByName.keys).union(camByName.keys)
            for key in allNames {
                if let ps = pldaByName[key], ps.count >= minSamples, let top = ps.max() {
                    merged[key] = CandidateScore(value: top, usesPLDA: true)
                } else if let cs = camByName[key], cs.count >= minSamples, let top = cs.max() {
                    merged[key] = CandidateScore(value: top, usesPLDA: false)
                }
            }
            scores[sp.id] = merged
        }

        let streamOf = Dictionary(uniqueKeysWithValues: speakers.map { ($0.id, $0.stream) })
        let hasPLDA = Dictionary(uniqueKeysWithValues: speakers.map { ($0.id, ($0.pldaRho?.isEmpty == false)) })
        var out: [String: String] = [:]
        var used = Set<String>()
        for sp in speakers where eligible?.contains(sp.id) ?? true {
            guard let mine = scores[sp.id] else { continue }
            let ranked = mine.sorted {
                $0.value.value > $1.value.value || ($0.value.value == $1.value.value && $0.key < $1.key)
            }
            guard let top = ranked.first else { continue }
            let usesPLDA = top.value.usesPLDA
            let reqThreshold: Float = usesPLDA
                ? pldaThreshold
                : ((sp.stream == .system && hasPLDA[sp.id] == true) ? legacySystemCamThreshold : threshold)
            let reqMargin: Float = usesPLDA ? pldaMargin : margin
            guard top.value.value >= reqThreshold else { continue }
            if ranked.count > 1, top.value.value - ranked[1].value.value < reqMargin { continue }
            let key = top.key
            guard !takenKeys.contains(Naming.firstName(key)), !used.contains(key) else { continue }
            let rival = scores
                .filter { $0.key != sp.id && streamOf[$0.key] == sp.stream }
                .compactMap { $0.value[key]?.value }
                .max() ?? -1
            guard top.value.value - rival >= reqMargin else { continue }
            used.insert(key)
            out[sp.id] = spelling[key]?.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }?.key ?? key
        }
        return out
    }

    /// Matches active live PLDA voice clusters against `Voiceprint` and `KnownVoices` without mutating
    /// confirmed `typedNames`. Clusters with `< minLiveSeconds` still participate in ambiguity checks
    /// so two similar voices never race to claim the same name early in a call.
    public static func matchLive(
        clusters: [StreamKind: [(outputSlot: Int, totalSeconds: Double, rho: [Float])]],
        typedNames: [String: String],
        context: LiveAutoNameContext
    ) -> [String: String] {
        guard !context.isEmpty else { return [:] }
        var speakers: [Speaker] = []
        var eligible = Set<String>()
        for kind in [StreamKind.mic, .system] {
            for item in clusters[kind] ?? [] where !item.rho.isEmpty && item.totalSeconds >= 2.0 {
                let id = LiveLineBuilder.speakerID(kind, slot: item.outputSlot)
                speakers.append(Speaker(id: id, stream: kind, defaultLabel: id, talkSeconds: item.totalSeconds, pldaRho: item.rho))
                if item.totalSeconds >= minLiveSeconds, typedNames[id] == nil {
                    eligible.insert(id)
                }
            }
        }
        guard !eligible.isEmpty else { return [:] }

        var inferred: [String: String] = [:]
        var taken = Set(typedNames.values)
        let myFirst = context.myFirstName.map(Naming.firstName).flatMap { $0.isEmpty ? nil : $0 }

        if let myFirst, !context.voiceprintPlda.isEmpty {
            let alreadyTypedMe = typedNames.values.contains { Naming.firstName($0).lowercased() == myFirst.lowercased() }
            if !alreadyTypedMe,
               let meID = Voiceprint.match(speakers: speakers, samples: [], pldaSamples: context.voiceprintPlda),
               eligible.contains(meID) {
                inferred[meID] = myFirst
                eligible.remove(meID)
            }
            taken.insert(myFirst)
        }

        let mineLower = myFirst?.lowercased()
        let pldaKnown = context.knownSamples.filter {
            $0.pldaRho?.isEmpty == false && Naming.firstName($0.name).lowercased() != mineLower
        }
        if !pldaKnown.isEmpty, !eligible.isEmpty {
            let matched = match(speakers: speakers, samples: pldaKnown, taken: taken, eligible: eligible)
            for (id, n) in matched { inferred[id] = n }
        }
        return inferred
    }
}
