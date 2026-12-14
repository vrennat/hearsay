import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Storage retention (spec, Retention). Decided by `startedAt` age; 0 days means forever and
/// `RetentionPlan.untilTranscribed` (-1, chosen in Settings) waits for a completed, readable transcript.
public enum RetentionAction: String, Sendable, Equatable {
    /// Past the transcript limit: move the whole folder to the Trash.
    case trash
    /// Past the audio limit with a usable transcript: delete `audio/` for good.
    case removeAudio
}

public struct RetentionItem: Sendable, Equatable {
    public let id: String
    public let action: RetentionAction
    public let ageDays: Double
    var ageLimitDays: Int?
}

/// Meetings left alone and why; shown by `hearsay retention` so a missing action is explainable.
public struct RetentionSkip: Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable { case busy, noTranscript, audioAlreadyRemoved }
    public let id: String
    public let reason: Reason
}

public struct RetentionPlan: Sendable, Equatable {
    /// `keepAudioDays` value: delete audio once the meeting is transcribed, whatever its age.
    public static let untilTranscribed = -1
    private static let earliestStartedAt = Date(timeIntervalSince1970: 946_684_800) // 2000-01-01 UTC

    public var items: [RetentionItem] = []
    public var skipped: [RetentionSkip] = []

    public struct Input: Sendable {
        public let meeting: Meeting
        public let hasTranscript: Bool
        public init(meeting: Meeting, hasTranscript: Bool) { self.meeting = meeting; self.hasTranscript = hasTranscript }
    }

    /// Pure decision. `queued` holds ids the app has queued for processing (not a stored status).
    public static func make(
        _ inputs: [Input], now: Date, keepAudioDays: Int, keepTranscriptDays: Int, queued: Set<String> = []
    ) -> RetentionPlan {
        var plan = RetentionPlan()
        for input in inputs {
            let m = input.meeting
            let age = ageDays(m.startedAt, now: now)
            let untilTranscribed = keepAudioDays == Self.untilTranscribed
            let pastTranscript = keepTranscriptDays > 0 && age > Double(keepTranscriptDays)
            let pastAudio = untilTranscribed || (keepAudioDays > 0 && age > Double(keepAudioDays))
            guard pastTranscript || pastAudio else { continue }
            if m.status == .recording || m.status == .processing || queued.contains(m.id) {
                plan.skipped.append(RetentionSkip(id: m.id, reason: .busy)); continue
            }
            if pastTranscript {
                plan.items.append(RetentionItem(id: m.id, action: .trash, ageDays: age, ageLimitDays: keepTranscriptDays))
            } else if m.audioRemovedAt != nil {
                plan.skipped.append(RetentionSkip(id: m.id, reason: .audioAlreadyRemoved))
            } else if m.status != .done || !input.hasTranscript {
                plan.skipped.append(RetentionSkip(id: m.id, reason: .noTranscript))
            } else {
                plan.items.append(RetentionItem(id: m.id, action: .removeAudio, ageDays: age,
                                                ageLimitDays: untilTranscribed ? nil : keepAudioDays))
            }
        }
        return plan
    }

    public static func make(
        store: MeetingStore, now: Date = Date(), keepAudioDays: Int, keepTranscriptDays: Int, queued: Set<String> = []
    ) -> RetentionPlan {
        let inputs = store.loadAllMeetings().map { m in
            Input(meeting: m, hasTranscript: store.hasFile(m.id, MeetingStore.transcriptFile))
        }
        var plan = make(inputs, now: now, keepAudioDays: keepAudioDays, keepTranscriptDays: keepTranscriptDays, queued: queued)
        // Decode transcripts only for meetings eligible for permanent audio removal.
        plan.items = plan.items.filter { item in
            if item.action == .trash || hasUsableTranscript(item.id, store: store) { return true }
            plan.skipped.append(.init(id: item.id, reason: .noTranscript))
            return false
        }
        return plan
    }

    fileprivate static func ageDays(_ startedAt: Date, now: Date) -> Double {
        guard startedAt >= earliestStartedAt, startedAt <= now else { return 0 }
        return now.timeIntervalSince(startedAt) / 86_400
    }

    fileprivate static func hasUsableTranscript(_ id: String, store: MeetingStore) -> Bool {
        guard let transcript = try? store.loadTranscript(id) else { return false }
        return transcript.utterances.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

public enum Retention {
    private static let log = HearsayCore.logger("retention")
    // Recognize common recording and import formats even when type lookup is unavailable.
    private static let captureExtensions: Set<String> = [
        "aac", "ac3", "aif", "aifc", "aiff", "amr", "au", "caf", "flac",
        "m4a", "m4b", "m4p", "m4v", "mov", "mp3", "mp4", "mpeg", "mpg",
        "oga", "ogg", "opus", "snd", "wav", "wave", "wma",
    ]

    private static func unsealedURL(_ file: URL) -> URL {
        EncryptedFile.isEncrypted(file) ? file.deletingPathExtension() : file
    }

    private static func containsUnlistedCapture(in audio: URL, streams: [AudioStream]) throws -> Bool {
        let listedStems = Set(streams.map { stream in
            unsealedURL(URL(fileURLWithPath: stream.file, isDirectory: false)).deletingPathExtension().lastPathComponent
        })
        let files = try FileManager.default.contentsOfDirectory(at: audio, includingPropertiesForKeys: [.isDirectoryKey])
        return try files.contains { file in
            let unsealed = unsealedURL(file)
            let stem = unsealed.deletingPathExtension().lastPathComponent
            guard stem == "mic" || stem == "system", !listedStems.contains(stem) else { return false }
            let ext = unsealed.pathExtension.lowercased()
            guard !ext.isEmpty, try file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true else {
                return false
            }
            // Only a readable capture with zero frames can be treated as empty.
            if !EncryptedFile.isEncrypted(file), let capture = try? AVAudioFile(forReading: file) {
                return capture.length != 0
            }
            if captureExtensions.contains(ext) { return true }
            if let type = UTType(filenameExtension: ext), type.conforms(to: .audiovisualContent) { return true }
            // A sealed capture can have an extension this Mac does not recognize.
            guard EncryptedFile.isEncrypted(file) else { return false }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            return try handle.read(upToCount: EncryptedFile.magic.count) == EncryptedFile.magic
        }
    }

    private static func canSaveRemoval(for meeting: Meeting, at now: Date) -> Bool {
        // Numeric dates can decode outside the range JSONCoding can write as milliseconds.
        [meeting.startedAt, meeting.endedAt, now].compactMap { $0 }.allSatisfy { date in
            Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded()) != nil
        }
    }

    /// Carries out a plan. Re-reads each meeting first and re-checks its status, so a meeting that
    /// started processing after the plan was made is left alone. Returns the ids acted on.
    @discardableResult
    public static func apply(_ plan: RetentionPlan, store: MeetingStore, now: Date = Date()) -> [String] {
        let fm = FileManager.default
        var done: [String] = []
        for item in plan.items {
            do {
                var m = try store.loadMeeting(item.id)
                guard m.status != .recording, m.status != .processing else { continue }
                if let limit = item.ageLimitDays, RetentionPlan.ageDays(m.startedAt, now: now) <= Double(limit) {
                    continue
                }
                let folder = store.folder(item.id)
                switch item.action {
                case .trash:
                    try fm.trashItem(at: folder, resultingItemURL: nil)
                case .removeAudio:
                    guard m.status == .done, canSaveRemoval(for: m, at: now) else { continue }
                    let audio = folder.appendingPathComponent("audio", isDirectory: true)
                    let hasAudio = fm.fileExists(atPath: audio.path)
                    if hasAudio, try containsUnlistedCapture(in: audio, streams: m.streams) {
                        log.info("Retention kept audio for \(item.id, privacy: .public): unlisted capture")
                        continue
                    }
                    guard RetentionPlan.hasUsableTranscript(item.id, store: store) else { continue }
                    if hasAudio { try fm.removeItem(at: audio) }
                    m.streams = []
                    m.audioRemovedAt = now
                    try store.saveMeeting(m)
                }
                log.info("Retention \(item.action.rawValue, privacy: .public) \(item.id, privacy: .public)")
                done.append(item.id)
            } catch {
                log.error("Retention failed for \(item.id, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        return done
    }
}

/// Runs retention at launch and every 24 h. The app supplies the settings and the queued ids at fire
/// time so a settings change applies on the next run without rescheduling.
public final class RetentionScheduler: @unchecked Sendable {
    public static let interval: TimeInterval = 24 * 3600

    public struct Settings: Sendable {
        public let keepAudioDays: Int
        public let keepTranscriptDays: Int
        public let queued: Set<String>
        public init(keepAudioDays: Int, keepTranscriptDays: Int, queued: Set<String> = []) {
            self.keepAudioDays = keepAudioDays; self.keepTranscriptDays = keepTranscriptDays; self.queued = queued
        }
    }

    private let store: MeetingStore
    private let settings: @Sendable () -> Settings
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.tannervass.hearsay.retention", qos: .utility)

    public init(store: MeetingStore, settings: @escaping @Sendable () -> Settings) {
        self.store = store; self.settings = settings
    }

    /// Runs once now, then every 24 h until `stop()`.
    public func start() {
        queue.sync {
            timer?.cancel()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: Self.interval, leeway: .seconds(60))
            t.setEventHandler { [weak self] in self?.runOnce() }
            timer = t
            t.resume()
        }
    }

    public func stop() { queue.sync { timer?.cancel(); timer = nil } }

    @discardableResult
    public func runOnce(now: Date = Date()) -> [String] {
        let s = settings()
        guard s.keepAudioDays != 0 || s.keepTranscriptDays > 0 else { return [] }
        let plan = RetentionPlan.make(store: store, now: now, keepAudioDays: s.keepAudioDays,
                                      keepTranscriptDays: s.keepTranscriptDays, queued: s.queued)
        return Retention.apply(plan, store: store, now: now)
    }
}
