import AppKit
import ApplicationServices
import Combine
import HearsayCore
import ServiceManagement
import SwiftUI

/// Settings: General, Recording, Storage, Dictation, and Tools (custom vocabulary + CLI).
struct SettingsView: View {
    enum Tab: Hashable { case general, recording, storage, dictation, tools }
    @State private var tab: Tab

    init(initial: Tab = .general) { _tab = State(initialValue: initial) }

    var body: some View {
        TabView(selection: $tab) {
            GeneralPane()
                .tabItem { Label("General", systemImage: "gearshape") }.tag(Tab.general)
            RecordingPane()
                .tabItem { Label("Recording", systemImage: "record.circle") }.tag(Tab.recording)
            StoragePane()
                .tabItem { Label("Storage", systemImage: "internaldrive") }.tag(Tab.storage)
            DictationPane()
                .tabItem { Label("Dictation", systemImage: "mic.badge.plus") }.tag(Tab.dictation)
            ToolsPane()
                .tabItem { Label("Tools", systemImage: "terminal") }.tag(Tab.tools)
        }
        .frame(width: 540)
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    /// Sizes a pane's grouped `Form` to its content so the Settings window fits each tab without scrolling.
    func settingsPane() -> some View {
        formStyle(.grouped).scrollDisabled(true).fixedSize(horizontal: false, vertical: true)
    }
}

struct FormFooter: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

struct GeneralPane: View {
    @AppStorage(Prefs.userName, store: Prefs.defaults) private var userName = ""
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?
    @State private var autoUpdate = false
    private var model: AppModel { AppModel.shared }

    var body: some View {
        Form {
            Section {
                TextField("Your name", text: $userName, prompt: Text("First Last"))
                    .help("Used to recognize your voice across meetings")
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in setLoginItem(on) }
                    .help("Start Hearsay in the menu bar when you sign in")
            } footer: {
                if let loginError {
                    Label(loginError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote).foregroundStyle(.orange)
                } else {
                    FormFooter("Your name helps Hearsay recognize and label your voice in transcripts.")
                }
            }

            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        Button("Show in Finder") { NSWorkspace.shared.open(model.store.root) }
                        Button("Change…") { model.chooseMeetingsFolder() }
                            .disabled(!model.canChangeMeetingsFolder)
                            .help(model.meetingsFolderBlocked ?? "Choose where meetings are saved")
                    }
                } label: {
                    Text("Meetings folder")
                    PathCaption(path: model.store.root.path)
                }
                .accessibilityElement(children: .contain)
            } footer: {
                if model.options.root != nil {
                    FormFooter("Overridden for this launch with --root.")
                } else if let why = model.meetingsFolderBlocked {
                    FormFooter(why)
                } else {
                    FormFooter("Saved locally as plain Markdown, JSON, and audio files.")
                }
            }

            Section {
                LabeledContent("Version", value: HearsayCore.version)
                if Updater.isRunning {
                    Toggle(isOn: Binding(get: { _ = autoUpdate; return Updater.automaticallyChecks },
                                         set: { Updater.automaticallyChecks = $0; autoUpdate = $0 })) {
                        Text("Automatic updates")
                        Text("Checks daily and asks before installing.")
                    }
                    .onAppear { autoUpdate = Updater.automaticallyChecks }
                    LabeledContent("Updates") {
                        Button("Check Now") { Updater.checkForUpdates() }
                    }
                }
            }
        }
        .settingsPane()
    }

    private func setLoginItem(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = "Could not update login item: \(error.localizedDescription)"
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}

struct RecordingPane: View {
    @AppStorage(Prefs.cleanup, store: Prefs.defaults) private var cleanup = true
    @AppStorage(Prefs.notchPill, store: Prefs.defaults) private var notchPill = true
    @AppStorage(Prefs.pillDecibels, store: Prefs.defaults) private var pillDecibels = false
    @AppStorage(Prefs.promptOnCall, store: Prefs.defaults) private var promptOnCall = true
    private var model: AppModel { AppModel.shared }

    var body: some View {
        Form {
            Section {
                Toggle("Record microphone", isOn: Binding(
                    get: { !model.micMuted },
                    set: { model.setMicMuted(!$0) }
                ))
                Toggle("Record call audio", isOn: Binding(
                    get: { !model.callMuted },
                    set: { model.setCallMuted(!$0) }
                ))
            } header: {
                Text("Sources")
            } footer: {
                FormFooter("You can also click Mic or Call audio in the menu bar panel to mute either side live.")
            }

            Section {
                Toggle(isOn: $notchPill) {
                    Text("Floating recording timer")
                    Text("Shows elapsed time, levels, and pause/stop controls at the top of your screen.")
                }
                .onChange(of: notchPill) { _, _ in RecordingUI.shared.notchPillSettingChanged() }
                if notchPill {
                    Toggle(isOn: $pillDecibels) {
                        Text("Show mic level in dB")
                        Text("Displays live microphone dBFS in the timer (−28 to −9 dB is ideal speech; highlights when quiet or loud).")
                    }
                    .onChange(of: pillDecibels) { _, _ in RecordingUI.shared.notchPillSettingChanged() }
                }
                Toggle(isOn: $promptOnCall) {
                    Text("Prompt when a call starts")
                    Text("Offers to start recording when Zoom, Meet, Slack, Teams, or FaceTime uses your mic.")
                }
                .onChange(of: promptOnCall) { _, _ in IdleCallDetector.shared.settingsChanged() }
                Toggle(isOn: $cleanup) {
                    Text("Clean up filler words")
                    Text("Removes ums, uhs, and repeated words. Verbatim text stays in transcript.raw.md.")
                }
            } footer: {
                FormFooter("Hearsay prevents sleep while recording (including lid-close). \(Consent.reminder)")
            }
        }
        .settingsPane()
    }
}

struct StoragePane: View {
    @AppStorage(Prefs.keepAudioDays, store: Prefs.defaults) private var keepAudioDays = Prefs.defaultKeepAudioDays
    @AppStorage(Prefs.keepTranscriptDays, store: Prefs.defaults) private var keepTranscriptDays = Prefs.defaultKeepTranscriptDays

    var body: some View {
        Form {
            retention
            EncryptionSection()
        }
        .settingsPane()
    }

    private var retention: some View {
        Section {
            Picker("Keep audio", selection: $keepAudioDays) {
                ForEach(Self.choices(including: keepAudioDays), id: \.self) { Text(Self.days($0)).tag($0) }
            }
            Picker("Keep transcripts", selection: $keepTranscriptDays) {
                ForEach(Self.choices(including: keepTranscriptDays, audio: false), id: \.self) { Text(Self.days($0)).tag($0) }
            }
        } header: {
            Text("Retention")
        } footer: {
            FormFooter("Expired audio is deleted and expired meeting folders are moved to the Trash.")
        }
    }

    static let presets = [1, 7, 30, 90, 365, 0]

    static func choices(including n: Int, audio: Bool = true) -> [Int] {
        let base = presets.contains(n) ? presets : (presets.dropLast() + [n]).sorted() + [0]
        return audio ? [RetentionPlan.untilTranscribed] + base : base
    }

    static func days(_ n: Int) -> String {
        switch n {
        case RetentionPlan.untilTranscribed: "Until transcribed"
        case 0: "Forever"
        case 1: "24 hours"
        case 7: "1 week"
        case 30: "30 days"
        case 365: "1 year"
        default: "\(n) days"
        }
    }
}

struct DictationPane: View {
    @AppStorage(Prefs.dictation, store: Prefs.defaults) private var enabled = false
    @AppStorage(Prefs.dictationKey, store: Prefs.defaults) private var key = DictationKey.rightOption.rawValue
    @State private var trusted = AXIsProcessTrusted()
    private let poll = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                Toggle("Enable hold-to-talk dictation", isOn: $enabled)
                    .onChange(of: enabled) { _, _ in DictationController.shared.settingsChanged() }
                    .disabled(AppModel.shared.options.isTestInstance)
                Picker("Shortcut", selection: $key) {
                    ForEach(DictationKey.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                }
                .onChange(of: key) { _, _ in DictationController.shared.settingsChanged() }
                .disabled(!enabled)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    FormFooter("Hold to talk and release to paste. Tap quickly to lock hands-free; press Esc to cancel.")
                    if AppModel.shared.options.isTestInstance {
                        Label("Disabled during --root / --record-for test runs.", systemImage: "info.circle")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                LabeledContent {
                    HStack {
                        Label(trusted ? "Granted" : "Required",
                              systemImage: trusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(trusted ? .green : .orange)
                        Button("Open System Settings…") { DictationController.openAccessibilitySettings() }
                    }
                } label: {
                    Text("Accessibility")
                    Text(trusted ? "Pastes directly into the active text field with smart spacing."
                                 : "Needed for global shortcut capture and direct pasting.")
                }
            }
        }
        .settingsPane()
        .onReceive(poll) { _ in trusted = AXIsProcessTrusted() }
    }
}

/// Custom vocabulary (`glossary.txt`), `hearsay` CLI installation, and diagnostic log access.
struct ToolsPane: View {
    @State private var state = CLIInstall.state()
    @State private var glossaryText = ""
    @State private var saveTask: Task<Void, Never>?
    @State private var copiedPath = false
    @State private var error: String?
    private var model: AppModel { AppModel.shared }

    private var parsedGlossary: Glossary { Glossary(text: glossaryText) }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Custom vocabulary & replacements")
                            .font(.body.weight(.medium))
                        Spacer()
                        let g = parsedGlossary
                        let count = g.entries.count + g.terms.count
                        Text(count == 0 ? "Empty" : "\(count) \(count == 1 ? "entry" : "entries")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    TextEditor(text: $glossaryText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(height: 92)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
                        .onChange(of: glossaryText) { _, newValue in scheduleGlossarySave(newValue) }
                }
            } header: {
                Text("Vocabulary")
            } footer: {
                FormFooter("Saved to glossary.txt. Add one term per line (e.g. Sortformer) for acoustic boosting in meetings and dictation, or exact fixes like heer say => Hearsay.")
            }

            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        Label(state.title, systemImage: state == .installed ? "checkmark.circle.fill" : "terminal")
                            .foregroundStyle(state == .installed ? .green : .secondary)
                            .font(.callout)
                        if state != .installed {
                            Button(state == .other ? "Update Link" : "Install") {
                                do { try CLIInstall.install(); error = nil } catch { self.error = "Could not install: \(error.localizedDescription)" }
                                state = CLIInstall.state()
                            }
                        }
                    }
                } label: {
                    Text("hearsay CLI")
                    PathCaption(path: CLIInstall.link.path)
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }

                LabeledContent {
                    HStack(spacing: 8) {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(model.store.root.path, forType: .string)
                            copiedPath = true
                        } label: {
                            Label(copiedPath ? "Copied" : "Copy Path", systemImage: copiedPath ? "checkmark" : "doc.on.doc")
                        }
                        Button("Show Log") {
                            let logURL = FileManager.default.homeDirectoryForCurrentUser
                                .appendingPathComponent("Library/Logs/Hearsay.log")
                            NSWorkspace.shared.activateFileViewerSelecting([logURL])
                        }
                    }
                } label: {
                    Text("Diagnostics & scripting")
                    Text("Run hearsay --help in Terminal to search, export, or backfill voices.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Command Line")
            }
        }
        .settingsPane()
        .onAppear {
            glossaryText = Glossary.loadRawText(root: model.store.root)
            state = CLIInstall.state()
        }
    }

    private func scheduleGlossarySave(_ text: String) {
        saveTask?.cancel()
        let root = model.store.root
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            try? Glossary.saveRawText(text, root: root)
        }
    }
}

enum CLIInstall {
    enum State {
        case installed, other, missing
        var title: String {
            switch self {
            case .installed: "Installed"
            case .other: "External binary"
            case .missing: "Not installed"
            }
        }
    }

    static var cliPath: String { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/hearsay-cli").path }
    static var link: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/hearsay") }

    static func state() -> State {
        let fm = FileManager.default
        if let dest = try? fm.destinationOfSymbolicLink(atPath: link.path) {
            return URL(fileURLWithPath: dest, relativeTo: link.deletingLastPathComponent()).standardizedFileURL.path
                == URL(fileURLWithPath: cliPath).standardizedFileURL.path ? .installed : .other
        }
        return fm.fileExists(atPath: link.path) ? .installed : .missing
    }

    static func install() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil { try fm.removeItem(at: link) }
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: cliPath)
    }
}

struct PathCaption: View {
    let path: String
    var body: some View {
        Text((path as NSString).abbreviatingWithTildeInPath).font(.caption).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(path)
    }
}
