import FluidAudio
import Foundation

/// Shared lazy loader for `parakeet-ctc-110m` (`CtcModels`) and builder for `CustomVocabularyContext`
/// from `glossary.txt` (`wrong => Right`), meeting attendees, and confirmed speaker names.
/// Non-fatal when offline if `parakeet-ctc-110m` has not been downloaded yet.
public actor VocabBooster {
    public static let shared = VocabBooster()
    private static let log = HearsayCore.logger("vocab")

    /// Conservative dictation thresholds from FluidAudio #967: require acoustic preference (`cbw: 0`)
    /// and close string similarity (`0.7`) so spoken common words are never over-corrected.
    public static let dictationThresholds = VocabularyBoostingSession.Thresholds(cbw: 0, minSimilarity: 0.7)

    private var models: CtcModels?
    private var loading: Task<CtcModels?, Never>?

    public init() {}

    public func unload() {
        loading?.cancel()
        loading = nil
        models = nil
    }

    public func modelsIfAvailable() async -> CtcModels? {
        if let models { return models }
        if let loading { return await loading.value }
        let task = Task<CtcModels?, Never> {
            do {
                let loaded = try await CtcModels.downloadAndLoad(variant: .ctc110m)
                Self.log.info("CTC 110M vocabulary spotter loaded")
                return loaded
            } catch {
                Self.log.warning("CTC vocabulary spotter unavailable (continuing without acoustic boosting): \(String(describing: error), privacy: .public)")
                return nil
            }
        }
        loading = task
        let result = await task.value
        models = result
        loading = nil
        return result
    }

    /// Builds a `CustomVocabularyContext` from a `Glossary` (`right` as canonical term, `wrong` as alias)
    /// plus extra proper nouns (attendees, confirmed speaker names). Terms under 3 letters are skipped.
    public nonisolated static func context(
        glossary: Glossary = Glossary(entries: []),
        extraNames: [String] = []
    ) -> CustomVocabularyContext? {
        var aliasesByRight: [String: (canonical: String, aliases: [String])] = [:]
        var order: [String] = []

        func addTerm(_ rawText: String, alias: String? = nil) {
            let clean = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.filter(\.isLetter).count >= 3 else { return }
            let key = clean.lowercased()
            if aliasesByRight[key] == nil {
                order.append(key)
                aliasesByRight[key] = (clean, [])
            }
            if let alias {
                let a = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                if !a.isEmpty, a.caseInsensitiveCompare(clean) != .orderedSame,
                   !(aliasesByRight[key]?.aliases.contains(where: { $0.caseInsensitiveCompare(a) == .orderedSame }) ?? false) {
                    aliasesByRight[key]?.aliases.append(a)
                }
            }
        }

        for entry in glossary.entries {
            addTerm(entry.right, alias: entry.wrong)
        }
        for standalone in glossary.terms {
            addTerm(standalone)
        }
        for raw in extraNames {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.contains("@") {
                addTerm(Naming.firstName(trimmed))
            } else {
                addTerm(trimmed)
                let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
                if parts.count >= 2 {
                    for part in parts where part.filter(\.isLetter).count >= 4 {
                        addTerm(part)
                    }
                }
            }
        }

        let terms = order.compactMap { key -> CustomVocabularyTerm? in
            guard let item = aliasesByRight[key] else { return nil }
            return CustomVocabularyTerm(
                text: item.canonical,
                aliases: item.aliases.isEmpty ? nil : item.aliases
            )
        }
        guard !terms.isEmpty else { return nil }
        return CustomVocabularyContext(terms: terms)
    }
}
