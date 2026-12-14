import HearsayCore
import XCTest
@testable import Hearsay

final class SpeakerLabelTests: XCTestCase {
    @MainActor
    func testGuessedNameCarriesAQuestionMarkAndConfirmedNameDoesNot() throws {
        let store = MeetingStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: store.root) }
        var meeting = Meeting(id: "sample", title: "Demo", startedAt: Date(), status: .done)
        meeting.speakerNames = ["mic-1": "Alice", "sys-1": "Bob"]
        meeting.inferredSpeakers = ["sys-1"]
        try store.saveMeeting(meeting)
        try store.writeText("""
            {"speakers": [{"id": "mic-1", "stream": "mic"}, {"id": "sys-1", "stream": "system"}],
             "utterances": [{"speaker": "mic-1", "start": 0, "end": 1, "text": "One."},
                            {"speaker": "sys-1", "start": 1, "end": 2, "text": "Two."}]}
            """, id: meeting.id, name: MeetingStore.transcriptFile)
        let model = MeetingModel(meeting: meeting, store: store)
        defer { model.close() }

        XCTAssertEqual(model.speakerLabel("mic-1"), "Alice")
        XCTAssertEqual(model.speakerLabel("sys-1"), "Bob ?")

        // Confirm Names writes from its own window; the open meeting catches up on refresh.
        try NameReview.confirm([.init(meetingID: meeting.id, speaker: "sys-1")], name: "Bob", store: store)
        model.refreshNames()
        XCTAssertEqual(model.speakerLabel("sys-1"), "Bob")
    }

    @MainActor
    func testStatusShowsOnlyWhileTheFieldHoldsTheSavedName() {
        XCTAssertTrue(SpeakerRowView.showsNameStatus(savedName: "Alice", draft: "Alice"))
        XCTAssertTrue(SpeakerRowView.showsNameStatus(savedName: "Alice", draft: "Alice "))
        XCTAssertTrue(SpeakerRowView.showsNameStatus(savedName: "Alice ", draft: "Alice "))
        XCTAssertFalse(SpeakerRowView.showsNameStatus(savedName: "Alice", draft: "Bob"))
        XCTAssertFalse(SpeakerRowView.showsNameStatus(savedName: nil, draft: ""))
    }
}
