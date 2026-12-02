import AppKit
import HearsayCore
import SwiftUI

/// Hearsay's Control Center-style menu bar panel: status header, Start/Stop button, 6 interactive
/// control tiles (including click-to-mute Mic and Call Audio), active Calendar event, recent meetings,
/// and app actions.
struct MenuContent: View {
    let model: AppModel
    @Environment(\.openSettings) private var openSettings
    @State private var hovered: MenuControl?

    init(model: AppModel, hovered: MenuControl? = nil) {
        self.model = model
        _hovered = State(initialValue: hovered)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MenuHeader(model: model)
                .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 10)
            PrimaryAction(model: model, recording: MenuRecording.current(model))
                .padding(.horizontal, 14).padding(.bottom, 12)
            warnings
            Divider().padding(.horizontal, 14)

            MenuSectionHeader("Controls")
            ControlGrid(model: model, hovered: $hovered)
                .padding(.horizontal, 14).padding(.bottom, 12)

            if CalendarService.shared.current != nil {
                Divider().padding(.horizontal, 14)
                MenuSectionHeader("Up Next")
                CalendarLine(recording: MenuRecording.current(model) != nil)
                    .padding(.horizontal, 14).padding(.bottom, 10)
            }

            Divider().padding(.horizontal, 14)
            MenuSectionHeader("Recent")
            recentList.padding(.horizontal, 6).padding(.bottom, 6)

            Divider().padding(.horizontal, 14)
            VStack(spacing: 0) {
                MenuRow("Open Hearsay", systemImage: "macwindow", shortcut: "⌘O") {
                    MainWindowController.shared.show()
                }
                .keyboardShortcut("o", modifiers: .command)
                .help("Open the Hearsay meetings window")
                MenuRow("Settings…", systemImage: "gearshape", shortcut: "⌘,") { showSettings() }
                    .keyboardShortcut(",", modifiers: .command)
                    .help("Open Hearsay settings")
            }
            .padding(6)
            Divider().padding(.horizontal, 14)
            MenuRow("Quit", systemImage: "power", shortcut: "⌘Q") { NSApp.terminate(nil) }
                .keyboardShortcut("q", modifiers: .command)
                .help(model.isRecording ? "Stop recording and quit Hearsay" : "Quit Hearsay")
                .padding(6)
        }
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial)
        .onAppear { model.menuOpened() }
    }

    static let helpURL = URL(string: "https://github.com/vrennat/hearsay#readme")!

    @ViewBuilder private var warnings: some View {
        let rec = MenuRecording.current(model)
        let lines: [String] = (rec.map { $0.warnings.map(\.text).sorted() } ?? [])
            + (rec == nil ? [model.lastError].compactMap { $0 } : [])
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(lines, id: \.self) { w in
                    Label(w, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.orange)
                        .symbolRenderingMode(.hierarchical)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("Warning: \(w)")
                }
            }
            .padding(.horizontal, 14).padding(.bottom, 10)
        }
    }

    @ViewBuilder private var recentList: some View {
        if model.recent.isEmpty {
            Label("No meetings yet", systemImage: "tray")
                .font(.callout).foregroundStyle(.secondary)
                .padding(.horizontal, 8).frame(height: RecentRow.height, alignment: .leading)
        }
        ForEach(model.recent, id: \.id) { m in
            RecentRow(meeting: m, processing: model.queue.current == m.id, queued: model.queue.pending.contains(m.id)) {
                MeetingOpener.open(m)
            }
        }
    }

    private func showSettings() { Self.showSettings(openSettings) }

    static func showSettings(_ openSettings: OpenSettingsAction) {
        openSettings()
        NSApp.activate()
        DispatchQueue.main.async {
            for w in NSApp.windows where w.identifier?.rawValue.contains("Settings") == true || w.title.contains("Settings") {
                w.makeKeyAndOrderFront(nil)
                w.orderFrontRegardless()
            }
        }
    }

    static func elapsed(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    static func shortDuration(_ t: TimeInterval) -> String {
        let s = max(0, Int(t.rounded()))
        if s < 60 { return "\(max(1, s))s" }
        let m = s / 60
        if m < 60 { return "\(m)m" }
        let h = m / 60
        let rem = m % 60
        return rem == 0 ? "\(h)h" : "\(h)h \(rem)m"
    }
}

// MARK: Header and primary action

struct MenuHeader: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().interpolation(.high)
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            Text("Hearsay").font(.headline)
            Spacer()
            status
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var status: some View {
        Group {
            if let rec = MenuRecording.current(model) {
                if rec.paused {
                    Label("Paused", systemImage: "pause.circle.fill")
                        .foregroundStyle(.secondary)
                } else {
                    Label("Recording", systemImage: "record.circle.fill")
                        .foregroundStyle(.red)
                        .symbolEffect(.breathe, isActive: !reduceMotion)
                }
            } else if !model.queue.isIdle {
                Label(model.queue.busy.count > 1 ? "Transcribing \(model.queue.busy.count)" : "Transcribing",
                      systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
                    .symbolEffect(.rotate, isActive: !reduceMotion)
            } else {
                Label("Ready", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .symbolRenderingMode(.hierarchical)
    }
}

struct PrimaryAction: View {
    let model: AppModel
    let recording: MenuRecording?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let s = recording {
                Button { model.stop() } label: {
                    Label("Stop Recording", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered).tint(.red).foregroundStyle(.red).controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .help("Stop recording and transcribe (Return)")

                HStack(alignment: .firstTextBaseline) {
                    Text(s.title).font(.body.weight(.medium)).lineLimit(1).truncationMode(.tail)
                    Spacer()
                    Text(MenuContent.elapsed(s.elapsed)).font(.body.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityLabel("Elapsed")
                        .accessibilityValue(ElapsedLabel.spoken(s.elapsed))
                }
                .accessibilityElement(children: .combine)
            } else {
                Button { model.start() } label: {
                    Label("Start Recording", systemImage: "record.circle").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .help(CalendarService.shared.current.map { "Record “\($0.title)” (Return)" } ?? "Start recording (Return)")
            }
            Text(Consent.reminder)
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .fixedSize(horizontal: false, vertical: true)
                .help(Consent.detail)
        }
    }
}

struct MenuSectionHeader: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: Control tiles

enum MenuControl: Hashable, CaseIterable { case mic, call, live, pill, dictation, cleanup }

struct ControlGrid: View {
    let model: AppModel
    @Binding var hovered: MenuControl?
    @AppStorage(Prefs.notchPill, store: Prefs.defaults) private var notchPill = true
    @AppStorage(Prefs.pillDecibels, store: Prefs.defaults) private var pillDecibels = false
    @AppStorage(Prefs.dictation, store: Prefs.defaults) private var dictation = false
    @AppStorage(Prefs.cleanup, store: Prefs.defaults) private var cleanup = true

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
            ForEach(MenuControl.allCases, id: \.self) { c in
                let info = ControlInfo(c, model: model, notchPill: notchPill, pillDecibels: pillDecibels, dictation: dictation, cleanup: cleanup)
                ControlTile(info: info, hovered: hovered == c) {
                    switch c {
                    case .mic:
                        model.toggleMicMute()
                    case .call:
                        model.toggleCallMute()
                    case .live:
                        if model.isRecording {
                            MainWindowController.shared.showRecording()
                        } else {
                            MainWindowController.shared.show()
                        }
                    case .pill:
                        notchPill.toggle()
                        RecordingUI.shared.notchPillSettingChanged()
                    case .dictation:
                        dictation.toggle()
                        DictationController.shared.settingsChanged()
                    case .cleanup:
                        cleanup.toggle()
                    }
                }
                .contextMenu {
                    if c == .pill {
                        Button(pillDecibels ? "Hide Mic Level (dB)" : "Show Mic Level (dB)") {
                            pillDecibels.toggle()
                            RecordingUI.shared.notchPillSettingChanged()
                        }
                    }
                }
                .disabled(info.disabled)
                .onHover { on in
                    if on { hovered = c } else if hovered == c { hovered = nil }
                }
            }
        }
    }
}

@MainActor
struct ControlInfo {
    enum Tone { case on, off, warning }
    let title: String
    let symbol: String
    let state: String
    let tone: Tone
    let isToggle: Bool
    let disabled: Bool
    let level: Float?
    let help: String

    init(_ c: MenuControl, model: AppModel, notchPill: Bool, pillDecibels: Bool = false, dictation: Bool, cleanup: Bool) {
        let s = MenuRecording.current(model)
        switch c {
        case .mic:
            let muted = s?.micMuted ?? model.micMuted
            let micDevice = AppModel.defaultMicName
            let warns = s?.warnings.filter {
                switch $0 { case .micSilent, .micFailed: return true; default: return false }
            } ?? []
            title = "Mic"; isToggle = true; disabled = false
            if muted {
                symbol = "mic.slash.fill"; state = "Muted"; tone = .off; level = nil
                help = "Click to unmute your microphone"
            } else if !warns.isEmpty {
                symbol = "mic.slash.fill"; state = "No audio"; tone = .warning; level = nil
                help = warns.map(\.text).sorted().joined(separator: ". ") + ". Click to mute."
            } else if let s {
                symbol = "mic.fill"; state = s.micActive ? "Live" : "Quiet"; tone = .on; level = s.micLevel
                help = "\(micDevice ?? "Microphone") — click to mute."
            } else {
                symbol = "mic.fill"; state = "On"; tone = .on; level = nil
                help = "\(micDevice.map { "Input: \($0)." } ?? "Microphone enabled.") Click to mute."
            }
        case .call:
            let muted = s?.callMuted ?? model.callMuted
            let warns = s?.warnings.filter {
                switch $0 { case .callSilent, .tapFailed: return true; default: return false }
            } ?? []
            title = "Call audio"; isToggle = true; disabled = false
            if muted {
                symbol = "speaker.slash.fill"; state = "Muted"; tone = .off; level = nil
                help = "Click to unmute call audio"
            } else if !warns.isEmpty {
                symbol = "speaker.slash.fill"; state = "No audio"; tone = .warning; level = nil
                help = warns.map(\.text).sorted().joined(separator: ". ") + ". Click to mute."
            } else if let s {
                symbol = "speaker.wave.3.fill"; state = s.callActive ? "Playing" : "Quiet"; tone = .on; level = s.systemLevel
                help = "Recording system and call audio. Click to mute."
            } else {
                symbol = "speaker.wave.2.fill"; state = "On"; tone = .on; level = nil
                help = "Call audio enabled. Click to mute."
            }
        case .live:
            let hasAny = s != nil || !model.recent.isEmpty
            title = "Transcript"; symbol = s == nil ? "doc.text" : "text.bubble.fill"; isToggle = false; level = nil
            disabled = !hasAny; tone = s == nil ? .off : .on
            state = s != nil ? "Live" : (hasAny ? "Latest" : "Empty")
            help = s != nil ? "Open live transcript" : (hasAny ? "Open your latest meeting transcript" : "No meetings yet")
        case .pill:
            title = "Timer"; symbol = "timer"; isToggle = true; level = nil
            disabled = false; tone = notchPill ? .on : .off
            state = notchPill ? (pillDecibels ? "On · dB" : "On") : "Off"
            help = notchPill ? "Floating timer active (right-click to toggle dB meter)" : "Show floating recording timer"
        case .dictation:
            let test = model.options.isTestInstance && !ProcessInfo.processInfo.arguments.contains { $0.hasPrefix("--preview-") }
            title = "Dictation"; symbol = dictation ? "waveform.badge.mic" : "waveform"; isToggle = true; level = nil
            disabled = test; tone = dictation && !test ? .on : .off
            state = test ? "Off" : (dictation ? Self.shortKeyTitle(DictationKey.current) : "Off")
            help = test ? "Unavailable in test runs"
                        : (dictation ? "Hold \(DictationKey.current.title) to dictate. Click to turn off."
                                     : "Turn on hold-to-talk dictation")
        case .cleanup:
            title = "Cleanup"; symbol = cleanup ? "text.badge.checkmark" : "text.badge.minus"; isToggle = true; level = nil
            disabled = false; tone = cleanup ? .on : .off; state = cleanup ? "On" : "Off"
            help = cleanup ? "Removing filler words and repeats" : "Keeping filler words verbatim"
        }
    }

    private static func shortKeyTitle(_ key: DictationKey) -> String {
        switch key {
        case .rightOption: "Right ⌥"
        case .rightCommand: "Right ⌘"
        case .fn: "Fn"
        }
    }
}

struct ControlTile: View {
    let info: ControlInfo
    let hovered: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                glyph
                    .frame(width: 32, height: 32)
                    .background(circleFill, in: Circle())
                    .overlay(Circle().stroke(circleColor.opacity(0.45), lineWidth: 2).scaleEffect(1 + pulse))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: pulse)
                    .padding(.bottom, 2)
                Text(info.title).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                Text(info.state).font(.caption2)
                    .foregroundStyle(info.tone == .warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity).padding(.vertical, 9)
            .background(hovered && isEnabled ? AnyShapeStyle(.fill.secondary) : AnyShapeStyle(.fill.quaternary),
                        in: RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
                    .strokeBorder(AnyShapeStyle(.separator), lineWidth: hovered || contrast == .increased ? 1 : 0)
            }
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(info.help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(info.title)
        .accessibilityValue(info.state)
        .accessibilityHint(info.help)
        .accessibilityAddTraits(info.isToggle ? [.isButton, .isToggle] : .isButton)
    }

    static let radius: CGFloat = 12

    private var glyph: some View {
        Image(systemName: info.symbol, variableValue: variable)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(info.tone == .off ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
    }

    private var variable: Double? {
        guard info.tone == .on, info.symbol.hasPrefix("speaker.wave"), let level = info.level else { return nil }
        return Double(MeterState.norm(level))
    }

    private var circleColor: Color {
        switch info.tone { case .on: .accentColor; case .off: .secondary; case .warning: .orange }
    }

    private var circleFill: AnyShapeStyle {
        info.tone == .off ? AnyShapeStyle(.quaternary) : AnyShapeStyle(circleColor)
    }

    private var pulse: CGFloat {
        guard info.tone == .on, let level = info.level, !reduceMotion else { return 0 }
        return CGFloat(MeterState.norm(level)) * 0.3
    }
}

// MARK: Rows

struct MenuRow: View {
    let title: String
    let systemImage: String
    var shortcut: String? = nil
    let action: () -> Void

    init(_ title: String, systemImage: String, shortcut: String? = nil, action: @escaping () -> Void) {
        self.title = title; self.systemImage = systemImage; self.shortcut = shortcut; self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage).frame(width: 18).accessibilityHidden(true)
                Text(title)
                Spacer()
                if let shortcut { Text(shortcut).foregroundStyle(.secondary).accessibilityHidden(true) }
            }
        }
        .buttonStyle(MenuRowStyle())
        .accessibilityLabel(title)
    }
}

struct MenuRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { RowBody(configuration: configuration) }

    struct RowBody: View {
        let configuration: Configuration
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.body)
                .foregroundStyle(hovering && isEnabled ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .padding(.horizontal, 8).frame(minHeight: 24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(hovering && isEnabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear),
                            in: RoundedRectangle(cornerRadius: 6))
                .opacity(configuration.isPressed ? 0.8 : 1)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

struct RecentRow: View {
    let meeting: Meeting
    let processing: Bool
    let queued: Bool
    let open: () -> Void
    @State private var copied = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let height: CGFloat = 36

    private var canCopy: Bool {
        AppModel.shared.store.hasFile(meeting.id, "transcript.md")
            || AppModel.shared.store.hasFile(meeting.id, MeetingStore.liveMarkdownFile)
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: open) {
                HStack(spacing: 8) {
                    Image(systemName: symbol)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(tint).frame(width: 18).accessibilityHidden(true)
                        .symbolEffect(.rotate, isActive: processing && !reduceMotion)
                        .symbolEffect(.breathe, isActive: meeting.status == .recording && !processing && !reduceMotion)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(meeting.title.isEmpty ? "Untitled meeting" : meeting.title)
                            .lineLimit(1).truncationMode(.tail)
                        Text(subtitle).font(.caption).opacity(0.75).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: Self.height)
            }
            .buttonStyle(MenuRowStyle())
            .help("Open “\(meeting.title)”")

            if canCopy {
                Button {
                    if AppModel.shared.copyTranscript(meeting) {
                        copied = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.2))
                            copied = false
                        }
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(copied ? Color.green : Color.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Copy Markdown transcript")
            }
        }
        .contextMenu {
            if canCopy {
                Button("Copy Transcript") { _ = AppModel.shared.copyTranscript(meeting) }
            }
            Button("Show in Finder") { AppModel.shared.reveal(meeting) }
        }
        .accessibilityElement(children: .contain)
    }

    private var subtitle: String {
        let rel = meeting.startedAt.formatted(.relative(presentation: .named))
        if !processing, !queued, meeting.status == .done, meeting.error == nil {
            if let d = meeting.duration, d > 0 {
                return "\(rel) · \(MenuContent.shortDuration(d))"
            }
            return rel
        }
        return "\(rel) · \(status)"
    }

    var status: String { MeetingStatusSymbol.word(meeting, processing: processing, queued: queued) }

    private var symbol: String {
        MeetingStatusSymbol.name(meeting, processing: processing, queued: queued)
    }

    private var tint: Color {
        switch meeting.status {
        case .recording: .red
        case .failed: .orange
        default: .secondary
        }
    }
}

struct CalendarLine: View {
    let recording: Bool
    var body: some View {
        if let e = CalendarService.shared.current {
            Label {
                HStack(spacing: 6) {
                    Text(e.title.isEmpty ? "Untitled event" : e.title).lineLimit(1)
                    Spacer(minLength: 4)
                    Text("until \(e.end.formatted(date: .omitted, time: .shortened))").foregroundStyle(.secondary).fixedSize()
                }
            } icon: { Image(systemName: "calendar").foregroundStyle(.secondary) }
            .font(.callout)
            .accessibilityElement(children: .combine)
            .help(recording ? "Current calendar event" : "Next recording uses this title and attendee list")
        }
    }
}

enum MeetingStatusSymbol {
    static func word(_ m: Meeting, processing: Bool = false, queued: Bool = false) -> String {
        if processing { return "Transcribing" }
        if queued { return "Queued" }
        switch m.status {
        case .recording: return "Recording"
        case .recorded: return "Queued"
        case .processing: return "Transcribing"
        case .done: return m.error == "interrupted" ? "Interrupted" : "Transcribed"
        case .failed: return "Failed"
        }
    }

    static func name(_ m: Meeting, processing: Bool = false, queued: Bool = false) -> String {
        if processing { return "arrow.triangle.2.circlepath" }
        if queued { return "clock" }
        switch m.status {
        case .recording: return "record.circle.fill"
        case .recorded: return "clock"
        case .processing: return "arrow.triangle.2.circlepath"
        case .done: return m.error == nil ? "doc.text" : "exclamationmark.triangle"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }
}

struct MenuRecording {
    var title: String
    var elapsed: TimeInterval
    var micLevel: Float
    var systemLevel: Float
    var warnings: Set<RecordingSession.Warning>
    var micActive: Bool
    var callActive: Bool
    var micMuted: Bool = false
    var callMuted: Bool = false
    var paused: Bool = false

    @MainActor static func current(_ model: AppModel) -> MenuRecording? {
        if let s = model.session {
            return MenuRecording(title: s.meeting.title, elapsed: s.elapsed, micLevel: s.micLevel,
                                 systemLevel: s.systemLevel, warnings: s.warnings,
                                 micActive: s.micActive, callActive: s.callActive,
                                 micMuted: s.micMuted, callMuted: s.callMuted, paused: s.isPaused)
        }
        return MenuPreview.recording
    }
}
