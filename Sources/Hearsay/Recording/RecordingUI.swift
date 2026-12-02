import AppKit
import Foundation
import HearsayCore
import UserNotifications

/// Recording-time UI and wiring around `RecordingSession`: calendar at Start, the notch pill, the live
/// model, end detection and the "Meeting over?" prompt. `AppModel` and `RecordingSession` call the
/// hooks below; everything else lives here so the session stays about capture.
@MainActor
final class RecordingUI {
    static let shared = RecordingUI()
    private let log = HSLog("recording-ui")
    private let endWatch = EndWatch()
    private var askedNotifications = false
    private var pill: PillModel?
    private var lastPillSecond = -1
    private var finishing: Task<Void, Never>?
    private var micSilentAnnounced = false
    private var callSilentAnnounced = false
    private var wasPaused = false

    /// Launch: notification delegate and categories; `--preview-pill`.
    func install() {
        NotificationRouter.shared.install()
        EndWatch.registerCategory()
        IdleCallDetector.registerCategory()
        PillPreview.startIfRequested()
        MenuPreview.startIfRequested()
    }

    /// Before the meeting folder exists: notification permission (first recording) and the calendar event.
    func willStart() async -> CalendarPick.Event? {
        IdleCallDetector.shared.recordingWillStart()
        await finishing?.value
        if !askedNotifications, NotificationRouter.available, !AppModel.shared.options.isTestInstance {
            askedNotifications = true
            Notifier.requestAuthorization()
        }
        return await CalendarService.shared.lookup()
    }

    /// Title for `RecordingLifecycle.begin`: the event's, else active call window title via AX, else nil (date-time placeholder).
    static func title(for event: CalendarPick.Event?) -> String? {
        if let t = event?.title.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            return t
        }
        return AXCallContext.activeCallFallbackTitle()
    }

    /// "Meeting over?" in the pill, beside the notification. Without the pill only the notification shows.
    private func showEndPrompt(_ reason: String) {
        guard let pill else { return }
        pill.endPrompt = reason
        NotchPillController.shared.setExpanded(true)
    }

    func clearEndPrompt() {
        guard let pill, pill.endPrompt != nil else { return }
        pill.endPrompt = nil
        NotchPillController.shared.setExpanded(false)
        log.info("Meeting over? -> Keep going")
    }

    func didStart(_ s: RecordingSession, event: CalendarPick.Event?) {
        endWatch.onPrompt = { [weak self] in self?.showEndPrompt($0) }
        if let event { s.adoptCalendar(attendees: event.attendees, me: event.me) }
        let calendarEnd = event.map { $0.end.timeIntervalSince(s.startedAt) }
        endWatch.begin(meetingID: s.meetingID, startHost: s.startHostTime, calendarEnd: calendarEnd)
        LiveModel.shared.begin(meeting: s.meeting, store: s.store)
        micSilentAnnounced = false
        callSilentAnnounced = false
        Announce.post("Recording started: \(s.meeting.title). \(Consent.reminder)")
        if Prefs.notchPillOn {
            showRecordingPill(for: s)
        }
    }

    func notchPillSettingChanged() {
        guard let s = AppModel.shared.session else { return }
        if Prefs.notchPillOn {
            if let pill {
                let wantDB = Prefs.pillDecibelsOn
                if pill.showDecibels != wantDB {
                    pill.showDecibels = wantDB
                    NotchPillController.shared.relayout()
                }
            } else {
                showRecordingPill(for: s)
            }
        } else if pill != nil {
            NotchPillController.shared.hide()
            pill = nil
        }
    }

    private func showRecordingPill(for s: RecordingSession) {
        let m = PillModel(levels: Self.liveLevels)
        m.title = s.meeting.title
        m.elapsed = s.elapsed
        m.paused = s.isPaused
        m.onStop = { AppModel.shared.stop(reason: "pill Stop") }
        m.onKeepGoing = { RecordingUI.shared.clearEndPrompt() }
        m.onPause = { AppModel.shared.session.map { $0.setPaused(!$0.isPaused) } }
        pill = m
        lastPillSecond = Int(s.elapsed)
        NotchPillController.shared.show(model: m)
    }

    /// From the session's 10 Hz tick.
    func tick(_ s: RecordingSession, nowHost: Double, mic: AudioLevel, system: AudioLevel, callAppAudio: Bool) {
        // A pause is not the meeting going quiet: no end prompts while paused, and the silence clock
        // restarts at the resume.
        if s.isPaused { wasPaused = true } else {
            if wasPaused { wasPaused = false; endWatch.resumed(nowHost: nowHost) }
            endWatch.tick(nowHost: nowHost, mic: mic, system: system, callAppAudio: callAppAudio)
        }
        if let pill {
            if pill.paused != s.isPaused { pill.paused = s.isPaused }
            let sec = Int(s.elapsed)
            if sec != lastPillSecond { lastPillSecond = sec; pill.elapsed = s.elapsed }
            let micWarn = s.warnings.contains(.micSilent)
            let callWarn = s.warnings.contains(.callSilent)
            let warn = micWarn || callWarn
            let label = micWarn ? "No mic" : (callWarn ? "No call" : nil)
            if pill.warning != warn { pill.warning = warn }
            if pill.warningLabel != label { pill.warningLabel = label }
        }
        let silent = s.warnings.contains(.micSilent)
        if silent != micSilentAnnounced {
            micSilentAnnounced = silent
            Announce.post(silent ? "Warning: no microphone audio for 10 seconds" : "Microphone audio is back")
        }
        let callSilent = s.warnings.contains(.callSilent)
        if callSilent != callSilentAnnounced {
            callSilentAnnounced = callSilent
            Announce.post(callSilent ? "Warning: no call audio for 15 seconds" : "Call audio is back")
        }
    }

    /// Hides the pill and flushes the live transcript, then calls `processed` (enqueue). The next
    /// `willStart` waits for this, so a quick restart cannot interleave two meetings in the live engines.
    func didStop(_ s: RecordingSession, then processed: @escaping @MainActor () -> Void) {
        endWatch.end()
        wasPaused = false
        LiveModel.shared.end()
        NotchPillController.shared.hide()
        pill = nil
        Announce.post("Recording stopped. Transcribing \(s.meeting.title)")
        let previous = finishing
        finishing = Task {
            await previous?.value
            await LiveModel.shared.flushRenames()
            await LiveFeed.shared.finish()
            processed()
        }
    }

    /// Waits for the last stop's live flush and enqueue.
    func waitUntilFlushed() async { await finishing?.value }

    /// The display level per stream, read straight from the capture box at frame time; reads the floor
    /// once buffers stop for 0.3 s (`AudioLevel.displayLevel`).
    nonisolated static func liveLevels() -> (Float, Float) {
        let (m, s) = LevelBox.shared.snapshot()
        let now = HostClock.seconds(HostClock.now())
        return (m.displayLevel(now: now), s.displayLevel(now: now))
    }
}

/// Opening a recent meeting: the main window selects it (`AppModel` sets `handler` at launch), else Finder.
@MainActor
enum MeetingOpener {
    static var handler: ((Meeting) -> Void)?

    static func open(_ m: Meeting) {
        if let handler { handler(m) } else { AppModel.shared.reveal(m) }
    }
}
