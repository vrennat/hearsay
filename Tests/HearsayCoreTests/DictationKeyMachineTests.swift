import XCTest
@testable import HearsayCore

final class DictationKeyMachineTests: XCTestCase {
    func run(_ events: [DictationKeyMachine.Event]) -> ([DictationKeyMachine.Action], DictationKeyMachine.State) {
        var m = DictationKeyMachine()
        let actions = events.map { m.handle($0) }
        return (actions, m.state)
    }

    func testHoldAndReleaseFinishes() {
        let (a, s) = run([.keyDown(at: 0), .keyUp(at: 1.2)])
        XCTAssertEqual(a, [.start, .finish])
        XCTAssertEqual(s, .idle)
    }

    func testReleaseAtExactlyLatchTimeFinishes() {
        XCTAssertEqual(run([.keyDown(at: 10), .keyUp(at: 10.3)]).0, [.start, .finish])
    }

    func testOtherKeyWhileHoldingCancelsAndSwallowsRelease() {
        let (a, s) = run([.keyDown(at: 0), .otherKey(escape: false), .keyUp(at: 2)])
        XCTAssertEqual(a, [.start, .cancel, .none])
        XCTAssertEqual(s, .idle)
    }

    func testShortPressLatchesUntilNextPress() {
        let (a, s) = run([.keyDown(at: 0), .keyUp(at: 0.1), .otherKey(escape: false), .otherKey(escape: false),
                          .keyDown(at: 5), .keyUp(at: 5.1)])
        XCTAssertEqual(a, [.start, .none, .none, .none, .finish, .none])
        XCTAssertEqual(s, .idle)
    }

    func testEscCancelsWhenLatched() {
        let (a, s) = run([.keyDown(at: 0), .keyUp(at: 0.2), .otherKey(escape: true)])
        XCTAssertEqual(a, [.start, .none, .cancel])
        XCTAssertEqual(s, .idle)
    }

    func testEscWhileHoldingCancels() {
        XCTAssertEqual(run([.keyDown(at: 0), .otherKey(escape: true)]).0, [.start, .cancel])
    }

    func testIdleIgnoresStrayEvents() {
        let (a, s) = run([.keyUp(at: 0), .otherKey(escape: true), .otherKey(escape: false)])
        XCTAssertEqual(a, [.none, .none, .none])
        XCTAssertEqual(s, .idle)
    }

    func testStartsAgainAfterFinish() {
        XCTAssertEqual(run([.keyDown(at: 0), .keyUp(at: 1), .keyDown(at: 2), .keyUp(at: 2.05)]).0,
                       [.start, .finish, .start, .none])
    }

    func testDictationFormattingContextSpacingAndMidSentenceCasing() {
        // Unknown AX context leaves text trimmed as-is.
        XCTAssertEqual(DictationFormatting.format("  Sounds good. ", beforeCursor: nil, afterCursor: nil), "Sounds good.")
        // Empty field keeps sentence case and adds no extra spaces.
        XCTAssertEqual(DictationFormatting.format("Sounds good.", beforeCursor: "", afterCursor: ""), "Sounds good.")
        // Missing space after sentence-ending punctuation prepends space and keeps capital initial.
        XCTAssertEqual(DictationFormatting.format("Let's ship it.", beforeCursor: "Done.", afterCursor: ""), " Let's ship it.")
        // Mid-sentence after comma + space lowercases ordinary leading words without double-spacing.
        XCTAssertEqual(DictationFormatting.format("Can we bundle all of them?", beforeCursor: "Hey Alex, ", afterCursor: ""),
                       "can we bundle all of them?")
        // Preserves "I", contractions, acronyms, and protected proper nouns mid-sentence.
        XCTAssertEqual(DictationFormatting.format("I'm ready to test.", beforeCursor: "Honestly, ", afterCursor: ""),
                       "I'm ready to test.")
        XCTAssertEqual(DictationFormatting.format("API keys are set.", beforeCursor: "Check that ", afterCursor: ""),
                       "API keys are set.")
        XCTAssertEqual(
            DictationFormatting.format("Hearsay looks great.", beforeCursor: "I think ", afterCursor: "", protectedTerms: ["Hearsay"]),
            "Hearsay looks great."
        )
        // Mid-line insertion before existing lowercase continuation strips single trailing period and spaces cleanly.
        XCTAssertEqual(
            DictationFormatting.format("Right now.", beforeCursor: "Let's ship this ", afterCursor: "before dinner."),
            "right now "
        )
        // Newline starts a fresh sentence even without punctuation on the previous line.
        XCTAssertEqual(DictationFormatting.format("First item.", beforeCursor: "Agenda\n", afterCursor: ""), "First item.")
    }

    func testVocabBoosterBuildsCanonicalTermsAndAliases() {
        let glossary = Glossary(text: """
            heer say => Hearsay
            sort former => Sortformer
            ab => XY
            """)
        let ctx = VocabBooster.context(
            glossary: glossary,
            extraNames: ["Priya Ortiz", "alex.chen@example.com", "Hearsay"]
        )
        XCTAssertNotNil(ctx)
        let byText = Dictionary(uniqueKeysWithValues: (ctx?.terms ?? []).map { ($0.text, $0.aliases ?? []) })
        XCTAssertEqual(byText["Hearsay"], ["heer say"])
        XCTAssertEqual(byText["Sortformer"], ["sort former"])
        XCTAssertNil(byText["XY"])  // < 3 letters skipped
        XCTAssertNotNil(byText["Priya Ortiz"])
        XCTAssertNotNil(byText["Priya"])
        XCTAssertNotNil(byText["Ortiz"])
        XCTAssertNotNil(byText["Alex"])
    }
}
