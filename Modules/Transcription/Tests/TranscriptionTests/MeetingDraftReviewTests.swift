import Foundation
import ScribeAppCore
import XCTest
@testable import Transcription

/// The rows review shows for meeting drafts: which outbox request is a
/// draft's, and the headline and symbol shared by the window and notes panel.
final class MeetingDraftReviewTests: XCTestCase {
    private let session = UUID()

    private func request(id: UUID = UUID(), draftID: UUID? = nil) -> TranscriptionRequest {
        TranscriptionRequest(requestID: id, sourceURL: URL(fileURLWithPath: "/tmp/final.m4a"), modelProfileID: "default", draftID: draftID)
    }

    /// The placeholder row, the summary and reconciliation must recognise the
    /// same requests, including one published without the draft's ID.
    func testAPlaceholderIsQueuedByEitherRequestIdentity() throws {
        let draft = MeetingDraft(recorderSessionID: session, defaultTitle: "A", phase: .awaitingTranscription(.user))
        let cases: [(name: String, requests: [TranscriptionRequest], isPending: Bool)] = [
            ("the draft's ID", [request(draftID: draft.id)], true),
            ("the session's request ID only", [request(id: TranscriptionRequest.recorderRequestID(forSession: session))], true),
            ("another meeting's request", [request(id: TranscriptionRequest.recorderRequestID(forSession: UUID()), draftID: UUID())], false),
            ("no request", [], false),
        ]
        for (name, requests, isPending) in cases {
            XCTAssertEqual(MeetingDraftReconciler.hasPendingRequest(for: draft, in: requests), isPending, name)
            let row = try XCTUnwrap(MeetingDraftReviewMerger.files(
                drafts: [draft], runs: [], environment: .init(pendingRequests: requests)
            ).first, name)
            XCTAssertEqual(row.jobState, isPending ? .queued : .ready, name)
            XCTAssertTrue(row.isPlaceholder, name)
            let actions = MeetingDraftReconciler.actions(for: .init(drafts: [draft], pendingRequests: requests))
            XCTAssertEqual(actions, isPending ? [] : [.orphan(draftID: draft.id, reason: .recordingMissing)], name)
        }
    }

    func testStatusHeadlineAndSymbolPutAnUnsavedDraftFirst() throws {
        let start = Date(timeIntervalSince1970: 1_000)
        let now = start.addingTimeInterval(65)
        func row(_ state: TranscriptJobState, _ phase: MeetingDraftPhase, _ save: MeetingDraftSaveState = .saved) -> TranscriptReviewFile {
            let id = UUID()
            return TranscriptReviewFile(
                id: id.uuidString,
                sourceSnapshotURL: URL(fileURLWithPath: "/dev/null"),
                transcript: nil,
                jobState: state,
                draft: MeetingDraftSummary(id: id, revision: 1, title: nil, defaultTitle: "A", phase: phase, saveState: save, status: "Processing audio")
            )
        }
        let recording = TranscriptJobState.recording(startedAt: start, isPaused: false)
        let waiting = MeetingDraftPhase.awaitingTranscription(.user)
        let expected: [(TranscriptReviewFile, String, String)] = [
            (row(recording, .recording), "Recording \u{00B7} 01:05", "record.circle"),
            (row(recording, .recording, .notSaved(message: "Disk full")), "Not saved", "exclamationmark.triangle"),
            (row(.queued, waiting), "Queued", "waveform"),
            (row(.queued, waiting, .notSaved(message: "Disk full")), "Not saved", "exclamationmark.triangle"),
            (row(.ready, waiting), "Processing audio", "waveform"),
            (row(.ready, .orphaned(.recordingMissing)), "Processing audio", "note.text"),
        ]
        for (file, headline, symbol) in expected {
            XCTAssertEqual(file.statusHeadline(now: now), headline)
            XCTAssertEqual(file.statusSymbol, symbol)
        }
    }
}
