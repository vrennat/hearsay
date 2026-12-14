import AppKit
import HearsayCore
import Observation
import SwiftUI

/// State of the main "Hearsay" window: every meeting in the store, the sidebar search and selection,
/// and the `MeetingModel` of the selected meeting (or the Home Overview when `selection == nil`).
@MainActor @Observable
final class MainWindowModel {
    static let shared = MainWindowModel()

    private let log = HSLog("main-window")
    private(set) var meetings: [Meeting] = []
    private(set) var pendingNamesCount = 0
    var search = ""
    var selection: String? { didSet { if selection != oldValue { selectionChanged() } } }
    private(set) var detail: MeetingModel?
    var columns: NavigationSplitViewVisibility = .all
    var pendingDelete: Meeting?
    var pendingClearFailed = false
    /// `--preview-main` only: a seeded `recording` meeting stands in for a live session.
    var previewRecordingID: String?

    var recordingID: String? { AppModel.shared.session?.meetingID ?? previewRecordingID }

    var groups: [MeetingList.Group] {
        MeetingList.groups(MeetingList.filter(meetings, query: search), recordingID: recordingID)
    }

    var failedMeetings: [Meeting] {
        meetings.filter { $0.status == .failed && !isBusy($0) }
    }

    var recentTranscribed: [Meeting] {
        meetings
            .filter { $0.status == .done && $0.id != recordingID }
            .sorted { $0.startedAt > $1.startedAt }
    }

    func refresh() {
        let store = AppModel.shared.store
        meetings = store.loadAllMeetings()
        if let s = selection, !meetings.contains(where: { $0.id == s }) { selection = nil }
        let me = Prefs.userNameValue
        Task.detached(priority: .utility) {
            let count = NameReview.pending(store: store, me: me).count
            await MainActor.run { MainWindowModel.shared.pendingNamesCount = count }
        }
    }

    func selectInitialIfNeeded() {
        guard selection == nil else { return }
        if let liveID = recordingID {
            select(liveID)
        } else if let latest = recentTranscribed.first {
            select(latest.id)
        }
    }

    func select(_ id: String) {
        if !meetings.contains(where: { $0.id == id }) { refresh() }
        search = ""
        selection = id
        detail?.reload()
    }

    func reload(_ id: String) {
        refresh()
        if detail?.id == id { detail?.reload() }
    }

    func recordingStarted(_ id: String) {
        detail?.recordingStarted(id)
        refresh()
    }

    func storeChanged() {
        selection = nil
        refresh()
    }

    private func selectionChanged() {
        guard detail?.id != selection else { return }
        detail?.close()
        detail = selection.flatMap { id in meetings.first { $0.id == id } }
            .map { MeetingModel(meeting: $0, store: AppModel.shared.store, session: AppModel.shared.session) }
    }

    // MARK: Row actions

    func isBusy(_ m: Meeting) -> Bool { m.id == recordingID || AppModel.shared.queue.busy.contains(m.id) }

    func markdownURL(_ m: Meeting) -> URL? {
        let store = AppModel.shared.store
        return store.hasFile(m.id, "transcript.md") ? store.folder(m.id).appendingPathComponent("transcript.md") : nil
    }

    func copyMarkdownPath(_ m: Meeting) {
        guard let url = markdownURL(m) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
    }

    /// Moves the meeting's folder to the Trash (recoverable from Finder) and rewrites the index.
    func trash(_ m: Meeting) {
        guard !isBusy(m) else { return }
        let store = AppModel.shared.store
        if selection == m.id { selection = nil }
        do {
            try FileManager.default.trashItem(at: store.folder(m.id), resultingItemURL: nil)
            log.info("Moved \(m.id) to the Trash")
        } catch {
            log.error("Cannot move \(m.id) to the Trash: \(error)")
            NSSound.beep()
        }
        try? IndexRenderer.reindex(store: store)
        refresh()
        AppModel.shared.refreshRecent()
    }

    /// Moves every non-busy failed meeting folder to the Trash in one pass.
    func trashAllFailed() {
        let targets = failedMeetings
        guard !targets.isEmpty else { return }
        let store = AppModel.shared.store
        let targetIDs = Set(targets.map(\.id))
        if let s = selection, targetIDs.contains(s) { selection = nil }
        var trashed = 0
        for m in targets {
            do {
                try FileManager.default.trashItem(at: store.folder(m.id), resultingItemURL: nil)
                trashed += 1
            } catch {
                log.error("Cannot move failed meeting \(m.id) to Trash: \(error)")
            }
        }
        log.info("Moved \(trashed) failed meeting(s) to the Trash")
        try? IndexRenderer.reindex(store: store)
        refresh()
        AppModel.shared.refreshRecent()
    }
}
