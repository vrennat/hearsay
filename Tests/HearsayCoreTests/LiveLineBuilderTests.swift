import XCTest
@testable import HearsayCore

final class LiveLineBuilderTests: XCTestCase {
    func testTokensContinueWordsAcrossBatches() {
        var words: [Word] = []
        LiveLineBuilder.appendTokens([("\u{2581}G", 0.0, 0.1)], to: &words)
        LiveLineBuilder.appendTokens([("reat", 0.1, 0.3), (",", 0.3, 0.35), ("\u{2581}so", 0.5, 0.6), ("<blank>", 0.6, 0.7)], to: &words)
        LiveLineBuilder.appendTokens([("?", 4.0, 4.1)], to: &words)  // late punctuation does not stretch the word
        XCTAssertEqual(words, [Word(text: "Great,", start: 0, end: 0.3), Word(text: "so?", start: 0.5, end: 0.6)])
    }

    func testLinesSplitOnSpeakerAndPause() {
        let words = [
            Word(text: "hi", start: 0, end: 0.3), Word(text: "there", start: 0.4, end: 0.8),
            Word(text: "yes", start: 1.0, end: 1.3),   // slot 1 by overlap
            Word(text: "ok", start: 3.0, end: 3.2),    // no segment: must not impersonate slot 0
        ]
        let segs = [LiveLineBuilder.Segment(slot: 0, start: 0, end: 0.9), LiveLineBuilder.Segment(slot: 1, start: 0.95, end: 1.5)]
        let lines = LiveLineBuilder.lines(stream: .system, words: words, segments: segs)
        XCTAssertEqual(lines.map(\.speaker), ["sys-1", "sys-2", "sys-unknown"])
        XCTAssertEqual(lines.map(\.text), ["hi there", "yes", "ok"])
        XCTAssertEqual(lines.first?.end, 0.8)
    }

    func testUnmatchedAndAmbiguousWordsNeverBorrowANearbyVoice() {
        let word = Word(text: "synthetic", start: 2, end: 2.5)
        XCTAssertNil(LiveLineBuilder.slot(for: word, in: []))
        XCTAssertNil(LiveLineBuilder.slot(for: word, in: [.init(slot: 0, start: 1, end: 1.9)]))
        XCTAssertNil(LiveLineBuilder.slot(for: word, in: [.init(slot: 0, start: 2, end: 3), .init(slot: 1, start: 2, end: 3)]))
    }

    func testDelayedSegmentsRecoverFourVoicesWithoutChangingWords() {
        let words = (0..<4).map { Word(text: "synthetic", start: Double($0 * 2), end: Double($0 * 2) + 0.5) }
        let segments = (0..<4).map { LiveLineBuilder.Segment(slot: $0, start: Double($0 * 2), end: Double($0 * 2) + 1) }
        let pending = LiveLineBuilder.lines(stream: .system, words: words, segments: [])
        XCTAssertTrue(pending.allSatisfy { $0.speaker == "sys-unknown" })
        let resolved = LiveLineBuilder.lines(stream: .system, words: words, segments: segments)
        XCTAssertEqual(resolved.map(\.speaker), ["sys-1", "sys-2", "sys-3", "sys-4"])
        XCTAssertEqual(resolved.map(\.text), pending.map(\.text))
        XCTAssertEqual(LiveLineBuilder.diagnostics(words: words, segments: segments), "words=4 matched=4 uncertain=0 segmentSlots=4 matchedSlots=4 segments=4")
        XCTAssertEqual(LiveLineBuilder.diagnostics(words: words, segments: []), "words=4 matched=0 uncertain=4 segmentSlots=0 matchedSlots=0 segments=0")
    }

    func testDigitalSilenceDitherLeavesSpeechExactAndBoundsNoiseFloor() {
        var rng: UInt64 = 0x1234_5678_9ABC_DEF0
        let input: [Float] = [0, 0, 0, 0.25, -0.12, 0, 0]
        let out = LiveStreamDiarizer.ditherDigitalSilence(input, state: &rng)
        XCTAssertEqual(out[3], 0.25)
        XCTAssertEqual(out[4], -0.12)
        for idx in [0, 1, 2, 5, 6] {
            XCTAssertLessThanOrEqual(abs(out[idx]), 0.0004)
        }
        XCTAssertTrue([0, 1, 2, 5, 6].contains { out[$0] != 0 })
    }

    func testPLDASubClustererSplitsGluedRawSlotAtAcousticPause() async {
        struct StubEmbedder: LiveTurnEmbedder {
            let psi = [Double](repeating: 4.0, count: 8)
            func embedTurns(samples: [Float], spans: [Range<Int>]) async throws -> [LiveTurnFeatures] {
                spans.map { span in
                    // First half of buffer = voice A (+2.5), second half = voice B (-2.5)
                    let mid = (span.lowerBound + span.upperBound) / 2
                    let val = mid < 3 * 16_000 ? 2.5 : -2.5
                    return LiveTurnFeatures(rho: [Double](repeating: val, count: 8), psi: psi)
                }
            }
        }

        let embedder = StubEmbedder()
        // Verify closed-form PLDA LLR properties directly:
        let sameLLR = LiveVoiceClusterer.predictiveLLR(
            query: [Double](repeating: 2.5, count: 8),
            clusterMean: [Double](repeating: 2.5, count: 8),
            effectiveCount: 2.0,
            psi: embedder.psi
        )
        let diffLLR = LiveVoiceClusterer.predictiveLLR(
            query: [Double](repeating: -2.5, count: 8),
            clusterMean: [Double](repeating: 2.5, count: 8),
            effectiveCount: 2.0,
            psi: embedder.psi
        )
        let zeroPsiLLR = LiveVoiceClusterer.predictiveLLR(
            query: [2.5, 2.5],
            clusterMean: [-2.5, -2.5],
            effectiveCount: 2.0,
            psi: [0, 0]
        )
        XCTAssertGreaterThan(sameLLR, 5.0)
        XCTAssertLessThan(diffLLR, -5.0)
        XCTAssertEqual(zeroPsiLLR, 0.0, accuracy: 1e-12)

        // 3.0 s tone + 0.4 s digital silence pause + 3.2 s tone inside ONE glued rawSlot 0 segment [0, 6.6]:
        var samples = (0..<(3 * 16_000)).map { Float(0.08 * sin(Double($0) * 0.1)) }
        samples += [Float](repeating: 0, count: Int(0.4 * 16_000))
        samples += (0..<Int(3.2 * 16_000)).map { Float(0.08 * sin(Double($0) * 0.17)) }

        let glued = [LiveLineBuilder.Segment(slot: 0, start: 0.0, end: 6.6)]
        let clusterer = LiveVoiceClusterer()
        let refined = await clusterer.refine(
            rawSegments: glued,
            streamSamples: samples,
            origin: 0,
            settledBeforeSample: samples.count,
            stream: .system,
            embedder: embedder
        )
        XCTAssertEqual(refined.count, 2)
        XCTAssertNotEqual(refined[0].slot, refined[1].slot)

        let words = [
            Word(text: "Hello", start: 0.5, end: 1.0),
            Word(text: "world.", start: 1.2, end: 1.8),
            Word(text: "Reply", start: 3.8, end: 4.3),
            Word(text: "here.", start: 4.5, end: 5.0),
        ]
        let lines = LiveLineBuilder.lines(stream: .system, words: words, segments: refined)
        XCTAssertEqual(lines.map(\.speaker), ["sys-1", "sys-2"])
        XCTAssertEqual(lines.map(\.text), ["Hello world.", "Reply here."])
    }

    func testSoloMicFoldsMatchingMinorSlotWhileSystemKeepsSharedRoomSplit() async {
        struct SameVoiceEmbedder: LiveTurnEmbedder {
            func embedTurns(samples: [Float], spans: [Range<Int>]) async throws -> [LiveTurnFeatures] {
                spans.map { _ in
                    LiveTurnFeatures(
                        rho: [Double](repeating: 2.2, count: 8),
                        psi: [Double](repeating: 3.0, count: 8)
                    )
                }
            }
        }
        let samples = (0..<(16 * 16_000)).map { Float(0.08 * sin(Double($0) * 0.1)) }
        let raw = [
            LiveLineBuilder.Segment(slot: 0, start: 0.0, end: 12.0),
            LiveLineBuilder.Segment(slot: 1, start: 13.0, end: 15.5),
        ]

        let micClusterer = LiveVoiceClusterer()
        let micRefined = await micClusterer.refine(
            rawSegments: raw,
            streamSamples: samples,
            origin: 0,
            settledBeforeSample: samples.count,
            stream: .mic,
            embedder: SameVoiceEmbedder()
        )
        XCTAssertEqual(Set(micRefined.map(\.slot)).count, 1)

        let sysClusterer = LiveVoiceClusterer()
        let sysRefined = await sysClusterer.refine(
            rawSegments: raw,
            streamSamples: samples,
            origin: 0,
            settledBeforeSample: samples.count,
            stream: .system,
            embedder: SameVoiceEmbedder()
        )
        XCTAssertEqual(Set(sysRefined.map(\.slot)).count, 2)
    }
}
