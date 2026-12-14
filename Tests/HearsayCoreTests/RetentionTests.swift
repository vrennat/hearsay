import AVFoundation
import CryptoKit
import XCTest
@testable import HearsayCore

final class RetentionTests: XCTestCase {
    let now = TestSupport.date("2026-10-23T12:00:00.000Z")

    func meeting(_ id: String, daysAgo: Double, status: MeetingStatus = .done, audioRemoved: Bool = false) -> Meeting {
        Meeting(id: id, title: id, startedAt: now.addingTimeInterval(-daysAgo * 86_400), status: status,
                streams: [AudioStream(kind: .mic, file: "audio/mic.m4a")],
                audioRemovedAt: audioRemoved ? now : nil)
    }

    func plan(_ inputs: [RetentionPlan.Input], audio: Int = 30, transcript: Int = 365, queued: Set<String> = []) -> RetentionPlan {
        RetentionPlan.make(inputs, now: now, keepAudioDays: audio, keepTranscriptDays: transcript, queued: queued)
    }

    func testDecisionBranches() {
        let p = plan([
            .init(meeting: meeting("young", daysAgo: 10), hasTranscript: true),
            .init(meeting: meeting("audio-old", daysAgo: 40), hasTranscript: true),
            .init(meeting: meeting("no-transcript", daysAgo: 40), hasTranscript: false),
            .init(meeting: meeting("already", daysAgo: 40, audioRemoved: true), hasTranscript: true),
            .init(meeting: meeting("ancient", daysAgo: 400), hasTranscript: false),
            .init(meeting: meeting("recording", daysAgo: 400, status: .recording), hasTranscript: true),
            .init(meeting: meeting("processing", daysAgo: 40, status: .processing), hasTranscript: true),
            .init(meeting: meeting("queued", daysAgo: 40, status: .recorded), hasTranscript: true),
        ], queued: ["queued"])
        XCTAssertEqual(p.items.map(\.id), ["audio-old", "ancient"])
        XCTAssertEqual(p.items.map(\.action), [.removeAudio, .trash])
        XCTAssertEqual(p.skipped, [
            .init(id: "no-transcript", reason: .noTranscript),
            .init(id: "already", reason: .audioAlreadyRemoved),
            .init(id: "recording", reason: .busy),
            .init(id: "processing", reason: .busy),
            .init(id: "queued", reason: .busy),
        ])
    }

    func testZeroMeansForever() {
        let p = plan([.init(meeting: meeting("old", daysAgo: 4000), hasTranscript: true)], audio: 0, transcript: 0)
        XCTAssertEqual(p, RetentionPlan())
    }

    func testUntilTranscribedRemovesAudioAtAnyAge() {
        let p = plan([
            .init(meeting: meeting("fresh", daysAgo: 0), hasTranscript: true),
            .init(meeting: meeting("pending", daysAgo: 0), hasTranscript: false),
        ], audio: RetentionPlan.untilTranscribed, transcript: 0)
        XCTAssertEqual(p.items.map(\.id), ["fresh"])
        XCTAssertEqual(p.items.map(\.action), [.removeAudio])
        XCTAssertEqual(p.skipped, [.init(id: "pending", reason: .noTranscript)])
    }

    func testAudioOnlyLimit() {
        let p = plan([.init(meeting: meeting("old", daysAgo: 4000), hasTranscript: true)], audio: 7, transcript: 0)
        XCTAssertEqual(p.items.map(\.action), [.removeAudio])
    }

    func testPreviewAndApplyRequireDoneAndReadableNonblankTranscript() throws {
        let cases = ["failed", "recorded", "corrupt", "truncated", "empty", "blank", "locked"]
        for id in cases {
            let (store, audio) = try savedMeeting(id)
            let before = RetentionPlan.make(store: store, now: now, keepAudioDays: 30, keepTranscriptDays: 0)
            XCTAssertEqual(before.items.map(\.action), [.removeAudio], id)

            switch id {
            case "failed", "recorded":
                let status: MeetingStatus = id == "failed" ? .failed : .recorded
                try store.saveMeeting(meeting(id, daysAgo: 40, status: status))
            case "corrupt", "truncated":
                let json = id == "corrupt" ? "invalid JSON" : "{\"utterances\":["
                try Data(json.utf8).write(to: store.folder(id).appendingPathComponent(MeetingStore.transcriptFile))
            case "empty", "blank":
                var transcript = TestSupport.smallMeeting().1
                if id == "empty" {
                    transcript.utterances = []
                } else {
                    for index in transcript.utterances.indices { transcript.utterances[index].text = " \t\n" }
                }
                try store.saveTranscript(transcript, id: id)
            case "locked":
                try TestVault.lock(store)
                TranscriptKeys.set(nil, for: store.root)
                XCTAssertThrowsError(try store.loadTranscript(id)) {
                    XCTAssertEqual($0 as? CryptoError, .transcriptsLocked)
                }
            default:
                XCTFail("Unknown test case \(id)")
            }

            let after = RetentionPlan.make(store: store, now: now, keepAudioDays: 30, keepTranscriptDays: 0)
            XCTAssertEqual(after.items, [], id)
            XCTAssertEqual(after.skipped, [.init(id: id, reason: .noTranscript)], id)
            XCTAssertEqual(Retention.apply(before, store: store, now: now), [], id)
            XCTAssertTrue(FileManager.default.fileExists(atPath: audio.appendingPathComponent("mic.m4a").path), id)
            let saved = try store.loadMeeting(id)
            XCTAssertEqual(saved.streams, meeting(id, daysAgo: 40).streams, id)
            XCTAssertNil(saved.audioRemovedAt, id)
        }
    }

    func testPre2000ImportExpiresWithTranscriptButNotAudioLimit() throws {
        let id = "old-import"
        let (store, audio) = try savedMeeting(id)
        var imported = try store.loadMeeting(id)
        imported.startedAt = TestSupport.date("1999-12-31T23:59:59Z")
        try store.saveMeeting(imported)

        let audioOnly = RetentionPlan.make(store: store, now: now, keepAudioDays: 30, keepTranscriptDays: 0)
        XCTAssertEqual(audioOnly.items, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        let expired = RetentionPlan.make(store: store, now: now, keepAudioDays: 30, keepTranscriptDays: 365)
        XCTAssertEqual(expired.items.map(\.action), [.trash])
        XCTAssertEqual(Retention.apply(expired, store: store, now: now), [id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder(id).path))
    }

    func testAgeBasedAudioRetentionRequiresPlausibleStartedAt() throws {
        let missing = try JSONCoding.decoder().decode(Meeting.self, from: Data(#"{"id":"missing","status":"done"}"#.utf8))
        XCTAssertEqual(missing.startedAt, Date(timeIntervalSince1970: 0))
        var tooEarly = missing
        tooEarly.id = "before-2000"
        tooEarly.startedAt = TestSupport.date("1999-12-31T23:59:59Z")
        let future = meeting("future", daysAgo: -1)
        let inputs = [missing, tooEarly, future].map { RetentionPlan.Input(meeting: $0, hasTranscript: true) }
        XCTAssertEqual(plan(inputs, audio: 30, transcript: 0).items, [])
        XCTAssertEqual(plan(inputs, audio: 0, transcript: 365).items.map(\.id), ["before-2000"])
        let transcribed = plan(inputs, audio: RetentionPlan.untilTranscribed, transcript: 0)
        XCTAssertEqual(transcribed.items.map(\.id), ["future"])
        XCTAssertEqual(transcribed.items.map(\.action), [.removeAudio])

        var boundary = tooEarly
        boundary.startedAt = TestSupport.date("2000-01-01T00:00:00Z")
        let atCutoff = plan([.init(meeting: boundary, hasTranscript: true)], transcript: 0)
        XCTAssertEqual(atCutoff.items.map(\.action), [.removeAudio])

        let immediate = plan([.init(meeting: boundary, hasTranscript: true)], audio: RetentionPlan.untilTranscribed, transcript: 0)
        XCTAssertEqual(immediate.items.map(\.action), [.removeAudio])

        for changedDate in [tooEarly.startedAt, future.startedAt, now.addingTimeInterval(-86_400)] {
            let id = "date-changed"
            let (store, audio) = try savedMeeting(id)
            let agePlan = RetentionPlan.make(store: store, now: now, keepAudioDays: 30, keepTranscriptDays: 0)
            let untilPlan = RetentionPlan.make(store: store, now: now, keepAudioDays: RetentionPlan.untilTranscribed,
                                               keepTranscriptDays: 0)
            XCTAssertEqual(agePlan.items.map(\.action), [.removeAudio])
            var changed = try store.loadMeeting(id)
            changed.startedAt = changedDate
            try store.saveMeeting(changed)
            XCTAssertEqual(Retention.apply(agePlan, store: store, now: now), [])
            XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
            let protected = changedDate == tooEarly.startedAt
            XCTAssertEqual(Retention.apply(untilPlan, store: store, now: now), protected ? [] : [id])
            XCTAssertEqual(FileManager.default.fileExists(atPath: audio.path), protected)
        }
    }

    func testUntilTranscribedKeepsAudioIfMeetingDateCannotBeSaved() throws {
        let id = "unwritable-date"
        let (store, audio) = try savedMeeting(id)
        let metadata = store.folder(id).appendingPathComponent(MeetingStore.meetingFile)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: metadata)) as? [String: Any])
        json["startedAt"] = 1e30
        try JSONSerialization.data(withJSONObject: json).write(to: metadata)
        let plan = RetentionPlan.make(store: store, now: now, keepAudioDays: RetentionPlan.untilTranscribed,
                                      keepTranscriptDays: 0)
        XCTAssertEqual(plan.items.map(\.action), [.removeAudio])
        XCTAssertEqual(Retention.apply(plan, store: store, now: now), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
    }

    func testApplyIgnoresOnlyOffsetSidecarsMatchingListedStreams() throws {
        for (stream, name) in [("mic.m4a", "mic.json"), ("mic.m4a", "other.json"),
                               ("mic.m4a.enc", "mic.json"), ("mic.m4a.enc", "mic.m4a.json")] {
            let id = "sidecar-\(stream)-\(name)"
            let (store, audio) = try savedMeeting(id, stream: stream)
            try Data("{}".utf8).write(to: audio.appendingPathComponent(name))
            let plan = RetentionPlan.make(store: store, now: now, keepAudioDays: 30, keepTranscriptDays: 0)
            XCTAssertEqual(plan.items.map(\.action), [.removeAudio])
            let shouldRemove = name == "mic.json"
            XCTAssertEqual(Retention.apply(plan, store: store, now: now), shouldRemove ? [id] : [], name)
            XCTAssertEqual(FileManager.default.fileExists(atPath: audio.path), !shouldRemove, name)
            XCTAssertEqual(try store.loadMeeting(id).audioRemovedAt, shouldRemove ? now : nil, name)
        }
    }

    func testApplyKeepsUnlistedCapturesWithFrames() throws {
        for name in ["mic.caf", "backup.caf", "system.caf", "system.caf.enc", "system.aiff",
                     "system.aiff.enc", "system.bwf.enc"] {
            let id = "unlisted-\(name)"
            let (store, audio) = try savedMeeting(id)
            let plan = RetentionPlan.make(store: store, now: now, keepAudioDays: 30, keepTranscriptDays: 0)
            XCTAssertEqual(plan.items.map(\.action), [.removeAudio])
            let unlisted = audio.appendingPathComponent(name)
            let encrypted = EncryptedFile.isEncrypted(unlisted)
            let capture = encrypted ? unlisted.deletingPathExtension() : unlisted
            if capture.pathExtension == "bwf" {
                let wav = capture.deletingPathExtension().appendingPathExtension("wav")
                try writeCapture(wav, frames: 160)
                try FileManager.default.moveItem(at: wav, to: capture)
            } else {
                try writeCapture(capture, frames: 160)
            }
            XCTAssertEqual(try AVAudioFile(forReading: capture).length, 160)
            if encrypted {
                let sealed = try EncryptedFile.encrypt(Data(contentsOf: capture), key: SymmetricKey(size: .bits256))
                try sealed.write(to: unlisted)
                try FileManager.default.removeItem(at: capture)
            }
            let original = try Data(contentsOf: unlisted)
            XCTAssertEqual(Retention.apply(plan, store: store, now: now), [], name)
            XCTAssertEqual(try? Data(contentsOf: unlisted), original, name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: audio.appendingPathComponent("mic.m4a").path), name)
            let saved = try store.loadMeeting(id)
            XCTAssertEqual(saved.streams, meeting(id, daysAgo: 40).streams, name)
            XCTAssertNil(saved.audioRemovedAt, name)
        }
    }

    func testApplyKeepsUnreadableOrUnclassifiableUnlistedFiles() throws {
        // Some systems register BWF as audio. Exercise an unknown extension there too.
        for name in ["system.bwf", "system.bwf.enc", "system.unknownformat", "system.unknownformat.enc",
                     "mic.m4a.enc", "unknown", "system.txt"] {
            let id = "damaged-\(name)"
            let (store, audio) = try savedMeeting(id)
            try writeCapture(audio.appendingPathComponent("system.caf"), frames: 0)
            let unlisted = audio.appendingPathComponent(name)
            let damaged = Data("truncated".utf8)
            try damaged.write(to: unlisted)
            XCTAssertThrowsError(try AVAudioFile(forReading: unlisted), name)
            let plan = RetentionPlan.make(store: store, now: now, keepAudioDays: 30, keepTranscriptDays: 0)
            XCTAssertEqual(plan.items.map(\.action), [.removeAudio], name)
            XCTAssertEqual(Retention.apply(plan, store: store, now: now), [], name)
            XCTAssertEqual(try? Data(contentsOf: unlisted), damaged, name)
            let saved = try store.loadMeeting(id)
            XCTAssertEqual(saved.streams, meeting(id, daysAgo: 40).streams, name)
            XCTAssertNil(saved.audioRemovedAt, name)
        }
    }

    func testApplyIgnoresReadableZeroFrameCapture() throws {
        let id = "header-only"
        let (store, audio) = try savedMeeting(id)
        let header = audio.appendingPathComponent("system.caf")
        try writeCapture(header, frames: 0)
        XCTAssertEqual(try AVAudioFile(forReading: header).length, 0)
        let plan = RetentionPlan.make(store: store, now: now, keepAudioDays: 30, keepTranscriptDays: 0)
        XCTAssertEqual(Retention.apply(plan, store: store, now: now), [id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
    }

    private func savedMeeting(_ id: String, stream: String = "mic.m4a") throws -> (MeetingStore, URL) {
        let store = MeetingStore(root: try TestSupport.tempRoot())
        let audio = store.folder(id).appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: audio.appendingPathComponent(stream))
        var saved = meeting(id, daysAgo: 40)
        saved.streams[0].file = "audio/\(stream)"
        try store.saveMeeting(saved)
        try store.saveTranscript(TestSupport.smallMeeting().1, id: id)
        return (store, audio)
    }

    private func writeCapture(_ url: URL, frames: AVAudioFrameCount) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        guard frames > 0 else { return }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<Int(frames) { samples[index] = 0.25 }
        try file.write(from: buffer)
    }

    func testApplyRemovesAudioAndTrashes() throws {
        let store = MeetingStore(root: try TestSupport.tempRoot())
        for (id, days) in [("2026-01-01 0900 Old", 300.0), ("2026-09-01 0900 Mid", 50.0)] {
            var m = meeting(id, daysAgo: days)
            m.id = id
            try FileManager.default.createDirectory(at: store.folder(id).appendingPathComponent("audio"), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: store.folder(id).appendingPathComponent("audio/mic.m4a"))
            try store.saveMeeting(m)
            try store.saveTranscript(TestSupport.smallMeeting().1, id: id)
        }
        let p = RetentionPlan.make(store: store, now: now, keepAudioDays: 30, keepTranscriptDays: 200)
        XCTAssertEqual(p.items.map(\.action), [.trash, .removeAudio])
        let done = Retention.apply(p, store: store, now: now)
        XCTAssertEqual(done.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder("2026-01-01 0900 Old").path))
        let mid = try store.loadMeeting("2026-09-01 0900 Mid")
        XCTAssertEqual(mid.streams, [])
        XCTAssertEqual(mid.audioRemovedAt, now)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder(mid.id).appendingPathComponent("audio").path))
        // A second plan is a no-op for the trimmed meeting.
        XCTAssertEqual(RetentionPlan.make(store: store, now: now, keepAudioDays: 30, keepTranscriptDays: 200).items, [])
    }
}

final class CrashReportsTests: XCTestCase {
    func testListsHearsayReportsNewerThanDate() throws {
        let dir = try TestSupport.tempRoot()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        func make(_ name: String, _ offset: TimeInterval) throws {
            let url = dir.appendingPathComponent(name)
            try Data("{}".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: base.addingTimeInterval(offset)], ofItemAtPath: url.path)
        }
        try make("Hearsay-2026-10-01-old.ips", -10)
        try make("Hearsay-2026-10-02-new.ips", 10)
        try make("Hearsay-2026-10-03-newer.ips", 20)
        try make("Other-2026-10-02.ips", 10)
        try make("Hearsay-2026-10-02.txt", 10)
        let found = CrashReports.list(in: dir, since: base)
        XCTAssertEqual(found.map(\.url.lastPathComponent), ["Hearsay-2026-10-02-new.ips", "Hearsay-2026-10-03-newer.ips"])
        XCTAssertEqual(found.first?.date, base.addingTimeInterval(10))
        XCTAssertEqual(CrashReports.list(in: dir, since: nil).count, 3)

        let defaults = UserDefaults(suiteName: "hearsay-tests-\(UUID().uuidString)")!
        XCTAssertEqual(CrashReports.newSinceLastCheck(in: dir, defaults: defaults), [])
        CrashReports.markChecked(base.addingTimeInterval(15), defaults)
        XCTAssertEqual(CrashReports.newSinceLastCheck(in: dir, defaults: defaults).map(\.url.lastPathComponent), ["Hearsay-2026-10-03-newer.ips"])
    }
}
