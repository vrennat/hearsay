import AppKit
import Observation
import ApplicationServices
@preconcurrency import AVFoundation
import Foundation
import HearsayCore

/// The dictation hotkey key (setting `dictationKey`).
enum DictationKey: String, CaseIterable {
    case rightOption, rightCommand, fn

    var title: String {
        switch self { case .rightOption: "Right Option"; case .rightCommand: "Right Command"; case .fn: "Fn" }
    }
    var keyCode: UInt16 {
        switch self { case .rightOption: 61; case .rightCommand: 54; case .fn: 63 }
    }
    /// Whether the key is down in a `flagsChanged` event. Right Option / Right Command use the
    /// device-dependent bits (NX_DEVICERALTKEYMASK, NX_DEVICERCMDKEYMASK) so the left key does not count.
    func isDown(_ flags: NSEvent.ModifierFlags) -> Bool {
        switch self {
        case .rightOption: flags.rawValue & 0x40 != 0
        case .rightCommand: flags.rawValue & 0x10 != 0
        case .fn: flags.contains(.function)
        }
    }

    static var current: DictationKey { DictationKey(rawValue: Prefs.defaults.string(forKey: Prefs.dictationKey) ?? "") ?? .rightOption }
}

/// Thread-safe accumulator used when dictation shares `LiveFeed.shared`'s active 16 kHz mic stream
/// during a live meeting recording instead of opening a second `AVAudioEngine`.
private final class SharedDictationMicBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Float] = []
    func append(_ chunk: [Float]) { lock.lock(); samples += chunk; lock.unlock() }
    func drain() -> [Float] { lock.lock(); defer { lock.unlock() }; let out = samples; samples = []; return out }
}

/// Hold-to-talk dictation (spec, Dictation). Key rules live in `DictationKeyMachine`; this class owns
/// the event tap / monitors, the microphone (or shared meeting mic), the bubble and the paste.
/// Saves nothing; logs lengths and timings only. Off for test instances.
@MainActor @Observable
final class DictationController {
    static let shared = DictationController()
    static let idleModelUnloadSeconds: TimeInterval = 900
    private let log = HSLog("dictation")
    private let transcriber = DictationTranscriber()
    private var machine = DictationKeyMachine()
    private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?
    private var monitors: [Any] = []
    private var trustPoll: Timer?
    private var trusted = false
    private var key = DictationKey.rightOption
    private var capture: DictationCapture?
    private var sharedCapture: SharedDictationMicBuffer?
    private var startedAt = Date()
    private var prepared = false
    private var idleUnloadTask: Task<Void, Never>?

    /// Holding or latched and capturing; the menu bar icon observes this.
    var isActive: Bool { capture != nil || sharedCapture != nil }

    private var enabled: Bool { Prefs.dictationOn && !AppModel.shared.options.isTestInstance }

    /// At launch and whenever the Dictation settings change.
    func settingsChanged() {
        removeMonitors()
        trustPoll?.invalidate(); trustPoll = nil
        guard enabled else {
            if isActive { cancel(reason: "dictation turned off") }
            scheduleIdleUnload()
            return
        }
        key = DictationKey.current
        trusted = AXIsProcessTrusted()
        addMonitors()
        if !trusted {
            // Global key monitors receive nothing until Accessibility is granted; re-add them once it is.
            let t = Timer(timeInterval: 2, repeats: true) { _ in
                MainActor.assumeIsolated { DictationController.shared.checkTrust() }
            }
            RunLoop.main.add(t, forMode: .common)
            trustPoll = t
        }
        if !prepared {
            prepared = true
            Task { [transcriber, log] in
                do { try await transcriber.prepare() } catch { log.error("Dictation models did not load: \(error)") }
            }
        }
        log.info("Dictation on: key \(key.rawValue), accessibility \(trusted ? "granted" : "not granted"), tap \(eventTap != nil ? "cgEventTap" : "nsEvent")")
    }

    private func checkTrust() {
        guard AXIsProcessTrusted() else { return }
        log.info("Accessibility granted; upgrading key monitors to CGEvent tap")
        settingsChanged()
    }

    private func addMonitors() {
        if trusted, installCGEventTap() {
            return
        }
        let handler: (NSEvent) -> Void = { event in
            MainActor.assumeIsolated { _ = DictationController.shared.handle(event) }
        }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown], handler: handler) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown], handler: { event in
            let swallow = MainActor.assumeIsolated { DictationController.shared.handle(event) }
            return swallow ? nil : event
        }) {
            monitors.append(l)
        }
    }

    private func installCGEventTap() -> Bool {
        let mask = (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
            | (CGEventMask(1) << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, cgEvent, _ in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    MainActor.assumeIsolated { DictationController.shared.reenableTap() }
                    return Unmanaged.passUnretained(cgEvent)
                }
                guard type == .flagsChanged || type == .keyDown,
                      let nsEvent = NSEvent(cgEvent: cgEvent) else {
                    return Unmanaged.passUnretained(cgEvent)
                }
                let swallow = MainActor.assumeIsolated { DictationController.shared.handle(nsEvent) }
                return swallow ? nil : Unmanaged.passUnretained(cgEvent)
            },
            userInfo: nil
        ) else {
            return false
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        eventTapSource = source
        return true
    }

    private func reenableTap() {
        guard let eventTap else { return }
        CGEvent.tapEnable(tap: eventTap, enable: true)
        log.info("Re-enabled CGEvent tap after system timeout")
    }

    private func removeMonitors() {
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: false) }
        if let eventTapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), eventTapSource, .commonModes) }
        if let eventTap { CFMachPortInvalidate(eventTap) }
        eventTap = nil
        eventTapSource = nil
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
        machine.reset()
    }

    /// Returns `true` when the event should be swallowed (specifically `Esc` cancelling an active dictation
    /// so it does not also dismiss the user's open modal, dialog, or comment box).
    @discardableResult
    private func handle(_ event: NSEvent) -> Bool {
        let isEscapeKeyDown = event.type == .keyDown && event.keyCode == 53
        let e: DictationKeyMachine.Event
        switch event.type {
        case .flagsChanged where event.keyCode == key.keyCode:
            e = key.isDown(event.modifierFlags) ? .keyDown(at: event.timestamp) : .keyUp(at: event.timestamp)
        case .flagsChanged:
            // Another modifier: only its press counts as "another key".
            guard Self.modifierPressed(event) else { return false }
            e = .otherKey(escape: false)
        case .keyDown:
            e = .otherKey(escape: isEscapeKeyDown)
        default:
            return false
        }
        switch machine.handle(e) {
        case .none:
            return false
        case .start:
            start()
            return false
        case .finish:
            finish()
            return false
        case .cancel:
            cancel(reason: isEscapeKeyDown ? "escape" : "another key")
            return isEscapeKeyDown
        }
    }

    private static func modifierPressed(_ event: NSEvent) -> Bool {
        let f = event.modifierFlags
        switch event.keyCode {
        case 54, 55: return f.contains(.command)
        case 56, 60: return f.contains(.shift)
        case 58, 61: return f.contains(.option)
        case 59, 62: return f.contains(.control)
        case 63: return f.contains(.function)
        case 57: return f.contains(.capsLock)
        default: return false
        }
    }

    // MARK: Session

    private func start() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        guard AVCaptureDevice.authorizationStatus(for: .audio) != .denied else {
            DictationBubble.shared.show()
            DictationBubble.shared.finish(note: "Microphone access is off for Hearsay.", after: 2.5)
            machine.reset()
            return
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            machine.reset()
            return
        }
        startedAt = Date()
        DictationBubble.shared.show()
        let store = AppModel.shared.store
        let glossary = Glossary.load(root: store.root)
        let extraNames = Self.knownNamesSnapshot(store: store)
        let cleanup = Prefs.cleanupOn
        let transcriber = transcriber
        Task {
            await transcriber.configure(glossary: glossary, extraNames: extraNames, cleanup: cleanup)
            try? await transcriber.startStreaming { text in
                Task { @MainActor in DictationBubble.shared.update(text) }
            }
        }
        if AppModel.shared.isRecording, LiveFeed.shared.isCapturingMic {
            let shared = SharedDictationMicBuffer()
            sharedCapture = shared
            LiveFeed.shared.setDictationSink { samples in
                shared.append(samples)
                Task { try? await transcriber.appendStreaming(samples) }
            }
            log.info("Dictation started (sharing active meeting mic)")
            return
        }
        let c = DictationCapture()
        capture = c
        do {
            try c.start { samples in
                Task { try? await transcriber.appendStreaming(samples) }
            }
            log.info("Dictation started")
        } catch {
            log.error("Dictation mic did not start: \(error)")
            capture = nil
            machine.reset()
            DictationBubble.shared.finish(note: "Could not open the microphone.", after: 2.5)
        }
    }

    private func stopActiveCapture() -> [Float]? {
        if let shared = sharedCapture {
            LiveFeed.shared.setDictationSink(nil)
            sharedCapture = nil
            return shared.drain()
        }
        if let c = capture {
            capture = nil
            return c.stop()
        }
        return nil
    }

    private func cancel(reason: String) {
        guard let clip = stopActiveCapture() else { return }
        Task { [transcriber] in await transcriber.endStreaming() }
        DictationBubble.shared.finish()
        scheduleIdleUnload()
        log.info("Dictation cancelled (\(reason)) after \(String(format: "%.2f", Double(clip.count) / 16_000)) s")
    }

    private func finish() {
        guard let clip = stopActiveCapture() else { return }
        let held = Date().timeIntervalSince(startedAt)
        let store = AppModel.shared.store
        let protectedTerms = Glossary.load(root: store.root).entries.map(\.right) + Self.knownNamesSnapshot(store: store)
        scheduleIdleUnload()
        Task { [transcriber, log] in
            await transcriber.endStreaming()
            do {
                let r = try await transcriber.transcribe(clip)
                log.info("Dictation held \(String(format: "%.2f", held)) s, clip \(String(format: "%.2f", r.clipSeconds)) s, \(r.text.count) chars in \(String(format: "%.3f", r.seconds)) s")
                await MainActor.run { Paster.deliver(r.text, protectedTerms: protectedTerms) }
            } catch {
                log.error("Dictation transcription failed: \(error)")
                await MainActor.run { DictationBubble.shared.finish(note: "Dictation failed.", after: 2.5) }
            }
        }
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = Task { [weak self, transcriber] in
            try? await Task.sleep(for: .seconds(Self.idleModelUnloadSeconds))
            guard !Task.isCancelled, let self, !self.isActive else { return }
            self.prepared = false
            await transcriber.unload()
        }
    }

    private static func knownNamesSnapshot(store: MeetingStore) -> [String] {
        var names = Set<String>()
        if let me = Prefs.userNameValue { names.insert(me) }
        for m in AppModel.shared.recent {
            for a in m.attendees { names.insert(a) }
            for (id, n) in m.speakerNames where m.nameIsConfirmed(id) { names.insert(n) }
        }
        return Array(names)
    }

    static func openAccessibilitySettings() {
        // Also registers Hearsay in the list so the user only has to flip the switch.
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Puts dictated text into the focused app: formats spacing/casing against AX cursor context when
/// available, posts ⌘V through `CGEvent`, and restores the previous clipboard after 0.65 s using
/// `nspasteboard.org` transient markers so clipboard managers (Raycast, Maccy, Paste) stay clean.
@MainActor
enum Paster {
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    static let autoGeneratedType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")
    static let pasteableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXWebArea"]

    static func deliver(_ text: String, protectedTerms: [String] = []) {
        let bubble = DictationBubble.shared
        let rawTrimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTrimmed.isEmpty else { bubble.finish(); return }
        let pb = NSPasteboard.general
        guard AXIsProcessTrusted() else {
            write(rawTrimmed, to: pb, transient: false)
            bubble.update(rawTrimmed)
            bubble.finish(note: "Copied. Allow Accessibility in Settings to paste.", after: 2.5)
            return
        }
        let ctx = focusedTextContext()
        let formatted = ctx.acceptsText
            ? DictationFormatting.format(
                rawTrimmed,
                beforeCursor: ctx.before,
                afterCursor: ctx.after,
                protectedTerms: protectedTerms
            )
            : rawTrimmed
        let saved = snapshot(pb)
        write(formatted, to: pb, transient: ctx.acceptsText)
        postCommandV()
        if !ctx.acceptsText {
            bubble.finish(note: "Pasted; also left on the clipboard (no text field focused).", after: 2.5)
            return
        }
        bubble.finish()
        let ours = pb.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
            MainActor.assumeIsolated {
                guard pb.changeCount == ours else { return }  // something else was copied since
                if let saved, !saved.isEmpty, !saved.contains(where: { $0.types.contains(concealed) }) {
                    pb.prepareForNewContents(with: .currentHostOnly)
                    for item in saved where !item.types.contains(autoGeneratedType) {
                        item.setData(Data(), forType: autoGeneratedType)
                    }
                    pb.writeObjects(saved)
                } else {
                    pb.clearContents()
                }
            }
        }
    }

    private static func write(_ text: String, to pb: NSPasteboard, transient: Bool) {
        pb.prepareForNewContents(with: .currentHostOnly)
        pb.setString(text, forType: .string)
        if transient {
            pb.setData(Data(), forType: transientType)
            pb.setData(Data(), forType: autoGeneratedType)
        }
    }

    /// Copies of the current items (the originals belong to the pasteboard and go stale on clear).
    private static func snapshot(_ pb: NSPasteboard) -> [NSPasteboardItem]? {
        pb.pasteboardItems?.map { item in
            let copy = NSPasteboardItem()
            for t in item.types where t != transientType && t != autoGeneratedType {
                if let d = item.data(forType: t) { copy.setData(d, forType: t) }
            }
            return copy
        }
    }

    /// Reads whether the focused element accepts text and up to 120 UTF-16 code units before/after the
    /// selection (`kAXValueAttribute` + `kAXSelectedTextRangeAttribute`) for smart spacing and casing.
    static func focusedTextContext() -> (acceptsText: Bool, before: String?, after: String?) {
        let system = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let el = focused, CFGetTypeID(el) == AXUIElementGetTypeID() else {
            return (false, nil, nil)
        }
        let element = el as! AXUIElement  // CFTypeID checked above
        var role: CFTypeRef?, subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        var accepts = false
        if let r = role as? String, pasteableRoles.contains(r) { accepts = true }
        if let s = subrole as? String, pasteableRoles.contains(s) { accepts = true }
        if !accepts {
            var settable: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue {
                accepts = true
            } else if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success, settable.boolValue {
                accepts = true
            }
        }
        guard accepts else { return (false, nil, nil) }

        var rawValue: CFTypeRef?
        var rawRange: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &rawValue) == .success,
              let value = rawValue as? String,
              AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rawRange) == .success,
              let rangeObj = rawRange, CFGetTypeID(rangeObj) == AXValueGetTypeID() else {
            return (true, nil, nil)
        }
        let axRange = rangeObj as! AXValue
        var cfRange = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axRange, .cfRange, &cfRange) else {
            return (true, nil, nil)
        }
        let ns = value as NSString
        let loc = cfRange.location
        let len = max(0, cfRange.length)
        guard loc >= 0, loc + len <= ns.length else {
            return (true, nil, nil)
        }
        let window = 120
        let bStart = max(0, loc - window)
        let before = ns.substring(with: NSRange(location: bStart, length: loc - bStart))
        let aStart = loc + len
        let aLen = min(window, ns.length - aStart)
        let after = ns.substring(with: NSRange(location: aStart, length: aLen))
        return (true, before, after)
    }

    static func focusedAcceptsText() -> Bool {
        focusedTextContext().acceptsText
    }

    private static func postCommandV() {
        let src = CGEventSource(stateID: .combinedSessionState)
        let v: CGKeyCode = 9
        let down = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}
