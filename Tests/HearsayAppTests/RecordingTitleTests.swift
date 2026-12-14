import HearsayCore
import SwiftUI
import XCTest
@testable import Hearsay

@MainActor
final class RecordingTitleTests: XCTestCase {
    private func withRecording(_ test: (RecordingSession, MeetingModel) throws -> Void) throws {
        let store = MeetingStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: store.root) }
        let meeting = try RecordingLifecycle.begin(store: store, startedAt: Date(), title: "Original title")
        // Construct the session without starting devices or taking the recording lock.
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let session = RecordingSession(store: store, meeting: meeting, startHost: HostClock.now(),
                                       sleepGuard: SleepGuard(defaults: defaults), micMuted: true, callMuted: true)
        let model = MeetingModel(meeting: meeting, store: store, session: session)
        defer { model.close() }
        try test(session, model)
    }

    func testStopCommitsTitleTypedWithoutReturn() throws {
        try withRecording { session, model in
            let header = MeetingHeader(model: model)
            header.titleBinding.wrappedValue = "Typed without Return"
            XCTAssertEqual(header.titleBinding.wrappedValue, "Typed without Return")
            XCTAssertEqual(try model.store.loadMeeting(model.id), session.meeting)

            let stopped = session.stop(reason: "user")
            XCTAssertEqual(stopped.title, "Typed without Return")
            XCTAssertTrue(stopped.titleEditedByUser)
            XCTAssertEqual(try model.store.loadMeeting(model.id), stopped)
            model.recordingStopped(stopped)
            XCTAssertNil(model.titleDraft.text)
            XCTAssertEqual(header.titleBinding.wrappedValue, stopped.title)
        }
    }

    func testLiveDraftSurvivesReloadAndReselection() throws {
        try withRecording { session, model in
            MeetingHeader(model: model).titleBinding.wrappedValue = "Live draft"
            try MeetingEdits.setTitle(id: model.id, title: "CLI rename", store: model.store)
            model.reload()
            XCTAssertEqual(model.meeting.title, "CLI rename")
            XCTAssertEqual(MeetingHeader(model: model).titleBinding.wrappedValue, "Live draft")

            let reopened = MeetingModel(meeting: model.meeting, store: model.store, session: session)
            defer { reopened.close() }
            XCTAssertEqual(MeetingHeader(model: reopened).titleBinding.wrappedValue, "Live draft")
            XCTAssertEqual(session.stop(reason: "user").title, "Live draft")
            XCTAssertEqual(try model.store.loadMeeting(model.id).title, "Live draft")
        }
    }
}
