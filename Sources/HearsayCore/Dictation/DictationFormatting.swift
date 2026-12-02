import Foundation

/// Context-aware spacing, capitalization, and mid-line punctuation adjustment for dictated text
/// based on the text immediately before and after the focused insertion point / selection.
public enum DictationFormatting {
    private static let openingCharacters: Set<Character> = ["(", "[", "{", "\"", "'", "“", "‘", "/", "-", "–", "—", "@", "#"]
    private static let sentenceEnders: Set<Character> = [".", "?", "!", "…"]
    private static let midLineContinuations: Set<Character> = [",", ";", ":", ")", "]", "}"]

    /// Formats raw dictated `text` for insertion between `beforeCursor` and `afterCursor`.
    /// When both `beforeCursor` and `afterCursor` are `nil` (apps that do not expose AX text values),
    /// returns `text` trimmed without guessing casing or spacing.
    ///
    /// - Parameters:
    ///   - text: Dictated text after glossary and optional filler cleanup.
    ///   - beforeCursor: Up to ~120 characters immediately preceding the selection, or `nil` if unavailable.
    ///   - afterCursor: Up to ~120 characters immediately following the selection, or `nil` if unavailable.
    ///   - protectedTerms: Canonical proper nouns (from `glossary.txt`, attendees, speaker names) whose
    ///     leading capitalization should be preserved mid-sentence.
    public static func format(
        _ text: String,
        beforeCursor: String?,
        afterCursor: String?,
        protectedTerms: [String] = []
    ) -> String {
        var core = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !core.isEmpty else { return "" }
        guard beforeCursor != nil || afterCursor != nil else { return core }

        let protectedFirstWords = buildProtectedFirstWords(protectedTerms)

        if let beforeCursor, shouldLowercaseStart(beforeCursor: beforeCursor) {
            core = lowercasingFirstWordIfAppropriate(core, protectedFirstWords: protectedFirstWords)
        }

        if let afterCursor, shouldStripTrailingPeriod(core: core, afterCursor: afterCursor) {
            core.removeLast()
        }

        var prefix = ""
        if let lastBefore = beforeCursor?.last,
           !lastBefore.isWhitespace,
           !openingCharacters.contains(lastBefore) {
            prefix = " "
        }

        var suffix = ""
        if let firstAfter = afterCursor?.first,
           firstAfter.isLetter || firstAfter.isNumber {
            suffix = " "
        }

        return prefix + core + suffix
    }

    private static func buildProtectedFirstWords(_ terms: [String]) -> Set<String> {
        var out = Set<String>()
        for term in terms {
            guard let first = term.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isWhitespace).first else {
                continue
            }
            let word = String(first).trimmingCharacters(in: .punctuationCharacters)
            guard let initial = word.first, initial.isUppercase else { continue }
            out.insert(word.lowercased())
        }
        return out
    }

    private static func shouldLowercaseStart(beforeCursor: String) -> Bool {
        // Walk backwards past horizontal spaces; a newline means start of a fresh line/paragraph.
        for ch in beforeCursor.reversed() {
            if ch == "\n" || ch == "\r" { return false }
            if ch.isWhitespace { continue }
            if sentenceEnders.contains(ch) { return false }
            // Preceding token is a word character, comma, colon, semicolon, dash, etc. -> mid-sentence.
            return ch.isLetter || ch.isNumber || midLineContinuations.contains(ch) || ch == "-" || ch == "—" || ch == "–"
        }
        return false
    }

    private static func lowercasingFirstWordIfAppropriate(_ text: String, protectedFirstWords: Set<String>) -> String {
        guard let firstChar = text.first, firstChar.isUppercase else { return text }
        let rawFirstToken = String(text.prefix { !$0.isWhitespace })
        let cleanWord = rawFirstToken.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:()[]{}\"'“”"))
        guard !cleanWord.isEmpty else { return text }

        // Preserve "I" and its contractions ("I'm", "I'll", "I've", "I'd").
        if cleanWord == "I" || cleanWord.hasPrefix("I'") || cleanWord.hasPrefix("I’") {
            return text
        }
        // Preserve all-caps acronyms ("API", "PR", "UI", "URL").
        if cleanWord.count >= 2, cleanWord == cleanWord.uppercased(), cleanWord != cleanWord.lowercased() {
            return text
        }
        // Preserve known proper nouns from glossary / contacts.
        if protectedFirstWords.contains(cleanWord.lowercased()) {
            return text
        }

        return String(firstChar).lowercased() + text.dropFirst()
    }

    private static func shouldStripTrailingPeriod(core: String, afterCursor: String) -> Bool {
        guard core.hasSuffix("."), !core.hasSuffix("..") else { return false }
        // Keep periods on multi-sentence dictations.
        let withoutLast = core.dropLast()
        if withoutLast.contains(". ") || withoutLast.contains("? ") || withoutLast.contains("! ") {
            return false
        }
        for ch in afterCursor {
            if ch == "\n" || ch == "\r" { return false }
            if ch.isWhitespace { continue }
            if ch.isLowercase || midLineContinuations.contains(ch) {
                return true
            }
            return false
        }
        return false
    }
}
