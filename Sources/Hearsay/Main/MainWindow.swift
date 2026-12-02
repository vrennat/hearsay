import AppKit
import HearsayCore
import SwiftUI

/// The main "Hearsay" window: sidebar browser on the left, live/meeting view or Home Overview on the right.
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    static let shared = MainWindowController()
    private(set) var window: NSWindow?

    @discardableResult
    func show(revealSidebar: Bool = true, autoSelectLatest: Bool = true) -> NSWindow {
        let w = window ?? make()
        MainWindowModel.shared.refresh()
        if autoSelectLatest, !CommandLine.arguments.contains("--preview-main") {
            MainWindowModel.shared.selectInitialIfNeeded()
        }
        if revealSidebar, MainWindowModel.shared.selection == nil { MainWindowModel.shared.columns = .all }
        AppWindows.willShow()
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
        WindowInventory.log("main window")
        return w
    }

    @discardableResult
    func show(_ meeting: Meeting) -> NSWindow {
        let w = show(revealSidebar: false, autoSelectLatest: false)
        MainWindowModel.shared.select(meeting.id)
        return w
    }

    @discardableResult
    func showRecording() -> NSWindow {
        guard let m = AppModel.shared.session?.meeting else { return show() }
        return show(m)
    }

    private func make() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 720),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "Hearsay"
        w.isReleasedWhenClosed = false
        w.toolbarStyle = .unified
        if CommandLine.arguments.contains("--preview-dark") { w.appearance = NSAppearance(named: .darkAqua) }
        if CommandLine.arguments.contains("--preview-light") { w.appearance = NSAppearance(named: .aqua) }
        let container = NSView(frame: w.contentRect(forFrameRect: w.frame))
        let host = NSHostingView(rootView: MainWindowView(model: MainWindowModel.shared))
        host.sizingOptions = []
        host.sceneBridgingOptions = [.toolbars]
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        w.contentView = container
        w.contentMinSize = NSSize(width: 880, height: 480)
        w.center()
        w.setFrameAutosaveName("HearsayMainWindow")
        let content = w.contentRect(forFrameRect: w.frame)
        if content.width < w.contentMinSize.width || content.height < w.contentMinSize.height {
            w.setContentSize(NSSize(width: max(content.width, 1180), height: max(content.height, 720)))
            w.center()
        }
        w.delegate = self
        window = w
        return w
    }

    func windowWillClose(_ notification: Notification) {
        MainWindowModel.shared.selection = nil
    }
}

struct MainWindowView: View {
    @Bindable var model: MainWindowModel
    @State private var dropTargeted = false

    var body: some View {
        NavigationSplitView(columnVisibility: $model.columns) {
            MeetingSidebar(model: model)
                .navigationSplitViewColumnWidth(min: 245, ideal: 285, max: 380)
        } detail: {
            if let d = model.detail {
                MeetingView(model: d).id(d.id)
            } else {
                MainOverviewPane(model: model)
            }
        }
        .toolbar { MainToolbar(model: model) }
        .dropDestination(for: URL.self) { urls, _ in
            !AppModel.shared.importAudioFiles(urls).isEmpty
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 5]))
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        Label("Drop audio file to transcribe", systemImage: "waveform.badge.plus")
                            .font(.title3.weight(.semibold))
                            .padding(.horizontal, 18).padding(.vertical, 10)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
    }
}

struct MainToolbar: ToolbarContent {
    let model: MainWindowModel
    private var app: AppModel { AppModel.shared }

    var body: some ToolbarContent {
        if model.selection != nil {
            ToolbarItem(placement: .navigation) {
                Button {
                    model.selection = nil
                } label: {
                    Label("Overview", systemImage: "chevron.backward")
                }
                .help("Back to Overview")
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { app.toggleMicMute() } label: {
                Label(app.micMuted ? "Mic Muted" : "Mic On",
                      systemImage: app.micMuted ? "mic.slash.fill" : "mic.fill")
            }
            .foregroundStyle(app.micMuted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
            .help(app.micMuted ? "Unmute microphone" : "Mute microphone")

            Button { app.toggleCallMute() } label: {
                Label(app.callMuted ? "Call Muted" : "Call Audio On",
                      systemImage: app.callMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
            }
            .foregroundStyle(app.callMuted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
            .help(app.callMuted ? "Unmute call audio" : "Mute call audio")

            if app.isRecording {
                Button { app.stop() } label: {
                    Label("Stop", systemImage: "stop.fill").labelStyle(.titleAndIcon)
                }
                .tint(.red)
                .help("Stop recording and transcribe")
            } else {
                Button { MainWindowModel.startRecording() } label: {
                    Label("Record", systemImage: "record.circle.fill").labelStyle(.titleAndIcon)
                }
                .help("Start recording (\(Consent.reminder))")
            }
        }
    }
}

extension MainWindowModel {
    static func startRecording() {
        Task { @MainActor in
            guard await AppModel.shared.startRecording(), let id = AppModel.shared.session?.meetingID else { return }
            shared.select(id)
        }
    }
}

// MARK: Home Overview Pane

struct MainOverviewPane: View {
    @Bindable var model: MainWindowModel
    private var app: AppModel { AppModel.shared }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                heroCard

                if model.pendingNamesCount > 0 {
                    actionBanner(
                        icon: "person.wave.2.fill",
                        tint: .accentColor,
                        title: "\(model.pendingNamesCount) speaker \(model.pendingNamesCount == 1 ? "name" : "names") to confirm",
                        subtitle: "Confirming guesses teaches Hearsay to recognize those voices automatically.",
                        actionTitle: "Review Names…"
                    ) {
                        ConfirmNamesWindowController.shared.show()
                    }
                }

                if !model.failedMeetings.isEmpty {
                    let count = model.failedMeetings.count
                    actionBanner(
                        icon: "exclamationmark.triangle.fill",
                        tint: .orange,
                        title: "\(count) failed \(count == 1 ? "recording" : "recordings")",
                        subtitle: "Short or silent clips with no detected speech.",
                        actionTitle: "Move All to Trash…"
                    ) {
                        model.pendingClearFailed = true
                    }
                }

                let recent = Array(model.recentTranscribed.prefix(8))
                if !recent.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Recent Meetings")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                        VStack(spacing: 6) {
                            ForEach(recent, id: \.id) { m in
                                OverviewMeetingCard(meeting: m) {
                                    model.select(m.id)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 640, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.vertical, 28)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder private var heroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let s = app.session {
                HStack(spacing: 10) {
                    Image(systemName: "record.circle.fill")
                        .foregroundStyle(.red)
                        .font(.title3)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.meeting.title.isEmpty ? "Recording in progress" : s.meeting.title)
                            .font(.title3.weight(.semibold))
                        Text("Elapsed \(MenuContent.elapsed(s.elapsed))")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Open Live Transcript") {
                        model.select(s.meetingID)
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Stop") { app.stop() }
                        .buttonStyle(.bordered).tint(.red)
                }
            } else {
                HStack(alignment: .center, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let cal = CalendarService.shared.current, !cal.title.isEmpty {
                            Label("Up next until \(cal.end.formatted(date: .omitted, time: .shortened))", systemImage: "calendar")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(cal.title)
                                .font(.title2.weight(.semibold))
                                .lineLimit(1)
                        } else {
                            Text(model.meetings.isEmpty ? "Record your first meeting" : "Ready to record")
                                .font(.title2.weight(.semibold))
                        }
                        Text("On-device transcription & speaker separation. \(Consent.reminder)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 12)
                    Button { MainWindowModel.startRecording() } label: {
                        Label("Start Recording", systemImage: "record.circle.fill")
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut("n")
                }

                Divider()

                HStack(spacing: 10) {
                    let micLabel = AppModel.defaultMicName.map { app.micMuted ? "Mic Muted" : "Mic · \($0)" }
                        ?? (app.micMuted ? "Mic Muted" : "Mic On")
                    sourceChip(
                        title: micLabel,
                        symbol: app.micMuted ? "mic.slash.fill" : "mic.fill",
                        active: !app.micMuted,
                        action: { app.toggleMicMute() }
                    )
                    sourceChip(
                        title: app.callMuted ? "Call Audio Muted" : "Call Audio On",
                        symbol: app.callMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                        active: !app.callMuted,
                        action: { app.toggleCallMute() }
                    )
                    Spacer()
                    Button("Import Audio…") { app.chooseAndImportAudio() }
                        .buttonStyle(.borderless)
                        .font(.callout.weight(.medium))
                    Text("·").foregroundStyle(.quaternary)
                    Button("Open Folder") { NSWorkspace.shared.open(app.store.root) }
                        .buttonStyle(.borderless)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(18)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator, lineWidth: 0.5)
        )
    }

    private func sourceChip(title: String, symbol: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .background(active ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05),
                            in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func actionBanner(icon: String, tint: Color, title: String, subtitle: String,
                              actionTitle: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(tint)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(actionTitle, action: action)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tint.opacity(0.22), lineWidth: 0.5)
        )
    }
}

struct OverviewMeetingCard: View {
    let meeting: Meeting
    let open: () -> Void
    @State private var hovering = false

    private var meta: String {
        var parts = [meeting.startedAt.formatted(date: .abbreviated, time: .shortened)]
        if let d = meeting.duration, d > 0 { parts.append(MenuContent.shortDuration(d)) }
        let names = Array(Set(meeting.speakerNames.values.filter { !$0.isEmpty })).sorted()
        if !names.isEmpty {
            parts.append(names.prefix(3).joined(separator: ", ") + (names.count > 3 ? " +\(names.count - 3)" : ""))
        } else if !meeting.attendees.isEmpty {
            parts.append("\(meeting.attendees.count) attendees")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                Image(systemName: "doc.text")
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(MeetingListRow.title(meeting))
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    Text(meta)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(hovering ? AnyShapeStyle(.fill.tertiary) : AnyShapeStyle(.fill.quinary),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: Sidebar

struct MeetingSidebar: View {
    @Bindable var model: MainWindowModel
    @FocusState private var searchFocused: Bool

    var body: some View {
        let groups = model.groups
        let failedCount = model.failedMeetings.count
        List(selection: $model.selection) {
            ForEach(groups) { g in
                Section(g.title) {
                    ForEach(g.meetings, id: \.id) { m in
                        MeetingListRow(meeting: m, recording: g.id == "recording",
                                       processing: AppModel.shared.queue.current == m.id,
                                       queued: AppModel.shared.queue.pending.contains(m.id))
                            .tag(m.id)
                            .contextMenu { menu(m) }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .onDeleteCommand {
            if let id = model.selection, let m = model.meetings.first(where: { $0.id == id }), !model.isBusy(m) {
                model.pendingDelete = m
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if failedCount > 0, model.search.trimmingCharacters(in: .whitespaces).isEmpty {
                VStack(spacing: 0) {
                    Divider()
                    HStack {
                        Label("\(failedCount) failed", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Clear…") { model.pendingClearFailed = true }
                            .buttonStyle(.borderless)
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.bar)
                }
            }
        }
        .overlay {
            if groups.isEmpty, !model.search.trimmingCharacters(in: .whitespaces).isEmpty {
                ContentUnavailableView.search(text: model.search)
            }
        }
        .searchable(text: $model.search, placement: .sidebar, prompt: "Search meetings")
        .searchFocused($searchFocused)
        .onReceive(NotificationCenter.default.publisher(for: .hearsayFindMeetings)) { _ in searchFocused = true }
        .confirmationDialog(deleteTitle, isPresented: deleteShown, titleVisibility: .visible, presenting: model.pendingDelete) { m in
            Button("Move to Trash", role: .destructive) { model.trash(m) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The meeting folder will be moved to the Trash and can be restored from Finder.")
        }
        .confirmationDialog(
            "Move \(failedCount) failed \(failedCount == 1 ? "recording" : "recordings") to the Trash?",
            isPresented: $model.pendingClearFailed,
            titleVisibility: .visible
        ) {
            Button("Move All Failed to Trash", role: .destructive) { model.trashAllFailed() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only failed recordings are moved to the Trash. Transcribed meetings are untouched.")
        }
    }

    @ViewBuilder private func menu(_ m: Meeting) -> some View {
        Button("Copy Transcript") { _ = AppModel.shared.copyTranscript(m) }
            .disabled(!AppModel.shared.store.hasFile(m.id, "transcript.md") && !AppModel.shared.store.hasFile(m.id, MeetingStore.liveMarkdownFile))
        Button("Copy Markdown Path") { model.copyMarkdownPath(m) }
            .disabled(model.markdownURL(m) == nil)
        Button("Show in Finder") { AppModel.shared.reveal(m) }
        Divider()
        Button("Move to Trash…", role: .destructive) { model.pendingDelete = m }
            .disabled(model.isBusy(m))
        if model.failedMeetings.count > 1 {
            Button("Move All Failed (\(model.failedMeetings.count)) to Trash…", role: .destructive) {
                model.pendingClearFailed = true
            }
        }
    }

    private var deleteTitle: String {
        "Move “\(model.pendingDelete.map(MeetingListRow.title) ?? "")” to the Trash?"
    }

    private var deleteShown: Binding<Bool> {
        Binding(get: { model.pendingDelete != nil }, set: { if !$0 { model.pendingDelete = nil } })
    }
}

extension Notification.Name {
    static let hearsayFindMeetings = Notification.Name("HearsayFindMeetings")
}

struct MeetingListRow: View {
    let meeting: Meeting
    let recording: Bool
    let processing: Bool
    let queued: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func title(_ m: Meeting) -> String { m.title.isEmpty ? "Untitled meeting" : m.title }

    private var word: String { recording ? "Recording" : MeetingStatusSymbol.word(meeting, processing: processing, queued: queued) }
    private var time: String { meeting.startedAt.formatted(date: .omitted, time: .shortened) }

    private var cleanSubtitle: String {
        if !recording, !processing, !queued, meeting.status == .done, meeting.error == nil {
            if let d = meeting.duration, d > 0 {
                return "\(time) · \(MenuContent.shortDuration(d))"
            }
            return time
        }
        return "\(time) · \(word)"
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: recording ? "record.circle.fill" : MeetingStatusSymbol.name(meeting, processing: processing, queued: queued))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(recording ? AnyShapeStyle(.red) : meeting.status == .failed ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .symbolEffect(.breathe, isActive: recording && !reduceMotion)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.title(meeting)).lineLimit(1)
                Group {
                    if recording {
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            Text("Recording · \(MenuContent.elapsed(ctx.date.timeIntervalSince(meeting.startedAt)))")
                                .monospacedDigit()
                        }
                    } else {
                        Text(cleanSubtitle)
                    }
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Self.title(meeting)), \(recording ? "recording now" : cleanSubtitle)")
        .help("\(meeting.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(word)")
    }
}
