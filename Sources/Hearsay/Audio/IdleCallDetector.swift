import AppKit
import CoreAudio
import Foundation
import HearsayCore
@preconcurrency import UserNotifications

/// Watches CoreAudio's process list while Hearsay is idle and prompts `"In a call — Record?"` in the
/// Notch Pill (and notification center) when a call app holds active microphone input.
@MainActor
final class IdleCallDetector {
    static let shared = IdleCallDetector()
    static let category = "call-detected"
    static let recordAction = "record"
    static let dismissAction = "not-now"
    static let requestID = "call-detected"

    private let log = HSLog("call-detect")
    private var tracker = IdleCallTracker(ownPID: getpid())
    private var timer: Timer?
    private var removeProcessListener: (() -> Void)?
    private var promptPill: PillModel?

    static func registerCategory() {
        let record = UNNotificationAction(identifier: recordAction, title: "Record", options: [])
        let dismiss = UNNotificationAction(identifier: dismissAction, title: "Not now", options: [])
        let cat = UNNotificationCategory(identifier: category, actions: [record, dismiss], intentIdentifiers: [], options: [])
        NotificationRouter.shared.register(cat) { action, _ in
            if action == recordAction || action == UNNotificationDefaultActionIdentifier {
                IdleCallDetector.shared.acceptPrompt()
            } else {
                IdleCallDetector.shared.dismissPrompt()
            }
        }
    }

    func install() {
        guard !AppModel.shared.options.isTestInstance,
              !CommandLine.arguments.contains(where: { $0.hasPrefix("--preview") }) else { return }
        settingsChanged()
    }

    func settingsChanged() {
        stopMonitoring()
        guard Prefs.promptOnCallOn,
              !AppModel.shared.options.isTestInstance,
              !CommandLine.arguments.contains(where: { $0.hasPrefix("--preview") }) else {
            hidePromptUI()
            return
        }
        tracker = IdleCallTracker(ownPID: getpid())
        removeProcessListener = CA.listen(CA.system, kAudioHardwarePropertyProcessObjectList) { [weak self] in
            MainActor.assumeIsolated { self?.poll() }
        }
        let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Called when a recording starts so any visible call prompt steps aside before the recording pill opens.
    func recordingWillStart() {
        tracker.clearPrompt()
        hidePromptUI()
    }

    /// Called when a recording stops so Hearsay does not immediately re-prompt for the call that just ended.
    func snoozeCurrentCall() {
        _ = tracker.poll(Self.activeCallProcesses(), now: ProcessInfo.processInfo.systemUptime)
        tracker.snoozeActive(now: ProcessInfo.processInfo.systemUptime)
        hidePromptUI()
    }

    func acceptPrompt() {
        log.info("In a call -> Record")
        tracker.snoozeActive(now: ProcessInfo.processInfo.systemUptime)
        hidePromptUI()
        AppModel.shared.start()
    }

    func dismissPrompt() {
        log.info("In a call -> Not now")
        tracker.snoozeActive(now: ProcessInfo.processInfo.systemUptime)
        hidePromptUI()
    }

    private func stopMonitoring() {
        timer?.invalidate()
        timer = nil
        removeProcessListener?()
        removeProcessListener = nil
    }

    private func poll() {
        guard Prefs.promptOnCallOn else { return }
        if AppModel.shared.isRecording || DictationController.shared.isActive {
            if promptPill != nil { hidePromptUI() }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        switch tracker.poll(Self.activeCallProcesses(), now: now) {
        case .none:
            break
        case .prompt(_, let fallbackApp, let pid):
            let bundle = Self.activeCallProcesses().first(where: { $0.pid == pid })?.bundleID
            let desc = AXCallContext.describeCall(pid: pid, bundleID: bundle, fallbackAppName: fallbackApp)
            showPrompt(appName: desc.appName, meetingTitle: desc.meetingTitle)
        case .dismiss:
            log.info("Call ended before prompt was answered; hiding prompt")
            hidePromptUI()
        }
    }

    private func showPrompt(appName: String, meetingTitle: String?) {
        let detail = meetingTitle ?? appName
        log.info("Detected active call (\(appName)); prompting to record")
        Announce.post("In a call on \(appName). Record with Hearsay?")

        if Prefs.notchPillOn {
            let m = PillModel(levels: { (AudioLevel.floor, AudioLevel.floor) })
            m.callPrompt = "\(detail) · Record?"
            m.onRecordCall = { IdleCallDetector.shared.acceptPrompt() }
            m.onDismissCall = { IdleCallDetector.shared.dismissPrompt() }
            promptPill = m
            NotchPillController.shared.show(model: m)
            NotchPillController.shared.setExpanded(true)
        }

        if NotificationRouter.available {
            let content = UNMutableNotificationContent()
            content.title = "In a call — Record?"
            content.body = "\(detail) is using your microphone."
            content.categoryIdentifier = Self.category
            content.sound = .default
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: Self.requestID, content: content, trigger: nil)
            )
        }
    }

    private func hidePromptUI() {
        if let promptPill, NotchPillController.shared.model === promptPill {
            NotchPillController.shared.hide()
        }
        promptPill = nil
        if NotificationRouter.available {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.requestID])
        }
    }

    nonisolated static func activeCallProcesses() -> [IdleCallPolicy.ActiveProc] {
        let objects = (try? CA.array(CA.system, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self)) ?? []
        return objects.compactMap { obj in
            guard let runningIn = try? CA.get(obj, kAudioProcessPropertyIsRunningInput, initial: UInt32(0)), runningIn != 0,
                  let pid = try? CA.get(obj, kAudioProcessPropertyPID, initial: pid_t(0)) else { return nil }
            let runningOut = ((try? CA.get(obj, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0))) ?? 0) != 0
            return IdleCallPolicy.ActiveProc(
                pid: pid,
                bundleID: CA.string(obj, kAudioProcessPropertyBundleID),
                hasInputDevice: CallAppMonitor.hasInputDevice(obj),
                isRunningOutput: runningOut
            )
        }
    }
}
