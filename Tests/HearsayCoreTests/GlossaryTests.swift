import Testing
@testable import HearsayCore

@Suite struct GlossaryTests {
    let g = Glossary(text: """
    # comment => ignored
    hear say => Hearsay
    fluid audio => FluidAudio
    reece => priya
    bad line
    """)

    @Test func parses() {
        #expect(g.entries.count == 3)
        #expect(g.terms == ["bad line"])
    }

    @Test func savesLoadsAndFeedsVocabBooster() throws {
        let root = try TestSupport.tempRoot()
        let raw = """
        # Custom vocabulary
        Sortformer
        heer say => Hearsay
        """
        try Glossary.saveRawText(raw, root: root)
        #expect(Glossary.loadRawText(root: root) == raw + "\n")
        let loaded = Glossary.load(root: root)
        #expect(loaded.terms == ["Sortformer"])
        #expect(loaded.entries.count == 1)
        let ctx = VocabBooster.context(glossary: loaded)
        let texts = Set(ctx?.terms.map(\.text) ?? [])
        #expect(texts.contains("Sortformer"))
        #expect(texts.contains("Hearsay"))
    }

    @Test func replacesWholeWordsIgnoringCase() {
        #expect(g.apply("I like hear say and Hear Say.") == "I like Hearsay and Hearsay.")
        #expect(g.apply("Fluid Audio rocks") == "FluidAudio rocks")
        #expect(g.apply("hear sayings") == "hear sayings")
    }

    @Test func preservesCaseForLowercaseReplacements() {
        #expect(g.apply("reece, Reece, REECE, reeces") == "priya, Priya, PRIYA, reeces")
    }

    @Test func appliesToTranscript() {
        let (_, t) = TestSupport.smallMeeting()
        let fixed = Glossary(text: "hello => Howdy").apply(to: t)
        #expect(fixed.utterances[1].text == "Howdy, Howdy again.")
        #expect(fixed.utterances[0] == t.utterances[0])
    }
}
