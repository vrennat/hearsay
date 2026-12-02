import Foundation

/// Your voice, built on the fly from mic speakers named with your first name in other meetings
/// (spec step 7). Measured on 15 meetings: you scored 0.70 to 0.90, other mic voices 0.54 or less.
public enum Voiceprint {
    public static let threshold: Float = 0.6
    public static let margin: Float = 0.15
    public static let pldaThreshold: Float = 0.55
    public static let pldaMargin: Float = 0.12

    /// One sample per other meeting: its mic speaker with a voice named `firstName` (the one with
    /// the most talk time if several are).
    public static func samples(store: MeetingStore, firstName: String, excluding id: String) -> [[Float]] {
        let key = firstName.lowercased()
        return store.listMeetingIDs().filter { $0 != id }.compactMap { other in
            guard let m = try? store.loadMeeting(other), let t = try? store.loadTranscript(other) else { return nil }
            return t.speakers
                .filter { s in s.stream == .mic && s.voice != nil && m.speakerNames[s.id].map { Naming.firstName($0).lowercased() } == key }
                .max { $0.talkSeconds < $1.talkSeconds }?.voice
        }
    }

    /// Channel-whitened 128-d PLDA `rho` samples from other meetings for `firstName`.
    public static func pldaSamples(store: MeetingStore, firstName: String, excluding id: String? = nil) -> [[Float]] {
        let key = firstName.lowercased()
        return store.listMeetingIDs().filter { $0 != id }.compactMap { other in
            guard let m = try? store.loadMeeting(other), let t = try? store.loadTranscript(other) else { return nil }
            return t.speakers
                .filter { s in s.stream == .mic && s.pldaRho != nil && m.speakerNames[s.id].map { Naming.firstName($0).lowercased() } == key }
                .max { $0.talkSeconds < $1.talkSeconds }?.pldaRho
        }
    }

    /// The mic speaker that is you. Prefers 128-d PLDA `rho` cosine (`0.55+`, margin `0.12`) when
    /// available, falling back to `CAM++` (`0.60+`, margin `0.15`).
    public static func match(speakers: [Speaker], samples: [[Float]], pldaSamples: [[Float]] = []) -> String? {
        if !pldaSamples.isEmpty {
            let pldaScored = speakers.filter { $0.stream == .mic }.compactMap { s -> (String, Float)? in
                guard let r = s.pldaRho, !r.isEmpty else { return nil }
                return (s.id, pldaSamples.map { VoiceEmbedder.cosine(r, $0) }.max() ?? -1)
            }.sorted { $0.1 > $1.1 }
            if !pldaScored.isEmpty {
                guard let best = pldaScored.first, best.1 >= pldaThreshold else { return nil }
                if pldaScored.count > 1, best.1 - pldaScored[1].1 < pldaMargin { return nil }
                return best.0
            }
        }
        guard !samples.isEmpty else { return nil }
        let scored = speakers.filter { $0.stream == .mic }.compactMap { s -> (String, Float)? in
            guard let v = s.voice, !v.isEmpty else { return nil }
            return (s.id, samples.map { VoiceEmbedder.cosine(v, $0) }.max() ?? -1)
        }.sorted { $0.1 > $1.1 }
        guard let best = scored.first, best.1 >= threshold else { return nil }
        if scored.count > 1, best.1 - scored[1].1 < margin { return nil }
        return best.0
    }
}
