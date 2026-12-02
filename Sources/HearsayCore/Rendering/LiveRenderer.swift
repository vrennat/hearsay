import Foundation

/// `live.md` from `live.json`.
public enum LiveRenderer {
    public static func markdown(_ live: LiveTranscript) -> String {
        var out = "# Live transcript\n\nUpdated \(Format.date(live.updatedAt))\n\n"
        for l in live.lines {
            let text = l.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let who: String
            if LiveLineBuilder.isUncertain(l.speaker) {
                who = "Speaker uncertain"
            } else if let typed = live.speakerNames[l.speaker] {
                who = typed
            } else if let guessed = live.inferredNames[l.speaker] {
                who = "\(guessed) (guessed)"
            } else {
                who = l.speaker
            }
            out += "[\(Format.clock(l.start))] **\(who):** \(text)\n\n"
        }
        return out
    }
}
