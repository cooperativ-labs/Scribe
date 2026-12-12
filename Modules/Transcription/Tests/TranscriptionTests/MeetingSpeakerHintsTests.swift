import Foundation
import Platform
import ScribeAppCore
import XCTest
@testable import Transcription

/// The speaker maximum and participants of a recording: what may change them,
/// when they freeze, and the count each way of transcribing then uses.
@MainActor
final class MeetingSpeakerHintsTests: XCTestCase {
    private var root: URL!
    private var draftsURL: URL { root.appendingPathComponent("drafts", isDirectory: true) }
    private let ana = UUID(), ben = UUID(), sam = UUID()

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Scribe Hints \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private var invitation: MeetingCalendarDefaults { .init(participantProfileIDs: [ana, ben], maximumSpeakers: 6) }

    // MARK: - Calendar defaults and edits

    func testCalendarFillsBothUntouchedFieldsOnceAndSavesThem() async throws {
        let lifecycle = await makeLifecycle()
        let draft = await start(lifecycle)
        var announced = 0
        lifecycle.didChange = { announced += 1 }
        lifecycle.applyCalendarDefaults(sessionID: draft.recorderSessionID, invitation)

        XCTAssertGreaterThan(announced, 0, "an open header is told")
        expect(lifecycle, draft.id, maximum: 6, .calendar, participants: [ana, ben], .calendar)
        lifecycle.applyCalendarDefaults(sessionID: draft.recorderSessionID, .init(participantProfileIDs: [sam], maximumSpeakers: 2))
        expect(lifecycle, draft.id, maximum: 6, .calendar, participants: [ana, ben], .calendar)

        await lifecycle.flush(draftID: draft.id)
        let stored = try storedDraft(draft.id)
        XCTAssertEqual(stored.participantProfileIDs, [ana, ben])
        XCTAssertEqual(stored.speakerHints, lifecycle.speakerHints(draftID: draft.id))
    }

    func testAnEditedFieldSurvivesALateResultThatFillsTheOther() async {
        let lifecycle = await makeLifecycle()
        let first = await start(lifecycle)
        lifecycle.setMaximumSpeakers(draftID: first.id, 3)
        lifecycle.applyCalendarDefaults(sessionID: first.recorderSessionID, invitation)
        expect(lifecycle, first.id, maximum: 3, .person, participants: [ana, ben], .calendar)

        let second = await start(lifecycle)
        lifecycle.setParticipantProfileIDs(draftID: second.id, [sam])
        lifecycle.applyCalendarDefaults(sessionID: second.recorderSessionID, invitation)
        expect(lifecycle, second.id, maximum: 6, .calendar, participants: [sam], .person)
    }

    func testClearingAnEmptyFieldIsAnEditTheCalendarRespects() async throws {
        let lifecycle = await makeLifecycle()
        let draft = await start(lifecycle)
        lifecycle.setParticipantProfileIDs(draftID: draft.id, [])
        lifecycle.setMaximumSpeakers(draftID: draft.id, nil)
        lifecycle.applyCalendarDefaults(sessionID: draft.recorderSessionID, invitation)
        expect(lifecycle, draft.id, maximum: nil, .person, participants: [], .person)

        // The origins are what keeps it clear after a relaunch.
        await lifecycle.flush(draftID: draft.id)
        let relaunched = await makeLifecycle()
        relaunched.applyCalendarDefaults(sessionID: draft.recorderSessionID, invitation)
        expect(relaunched, draft.id, maximum: nil, .person, participants: [], .person)
    }

    func testChangingOneFieldNeverChangesTheOtherAndBadMaximumsAreIgnored() async {
        let lifecycle = await makeLifecycle()
        let draft = await start(lifecycle)
        lifecycle.applyCalendarDefaults(sessionID: draft.recorderSessionID, invitation)
        lifecycle.setMaximumSpeakers(draftID: draft.id, 1)
        expect(lifecycle, draft.id, maximum: 1, .person, participants: [ana, ben], .calendar)
        for bad in [0, -1, 51] { lifecycle.setMaximumSpeakers(draftID: draft.id, bad) }
        lifecycle.setParticipantProfileIDs(draftID: draft.id, [])
        expect(lifecycle, draft.id, maximum: 1, .person, participants: [], .person)
        lifecycle.setMaximumSpeakers(draftID: draft.id, 50)
        XCTAssertEqual(lifecycle.speakerHints(draftID: draft.id)?.maximumSpeakers, 50)
    }

    /// Every save is reported back while later edits are still queued.
    func testQuickEditsAreNotUndoneByAnOlderSaveBeingReportedBack() async throws {
        let slow = MeetingDraftStore(directoryURL: draftsURL) { data, url in
            Thread.sleep(forTimeInterval: 0.01)
            try MeetingDraftStore.writePrivateFile(data, url)
        }
        let lifecycle = await MeetingDraftLifecycle(store: slow)
        let draft = await start(lifecycle)
        var chosen: [UUID] = []
        for count in 1 ... 12 {
            chosen = lifecycle.participantProfileIDs(draftID: draft.id) + [UUID()]
            lifecycle.setParticipantProfileIDs(draftID: draft.id, chosen)
            lifecycle.setMaximumSpeakers(draftID: draft.id, count)
            XCTAssertTrue(lifecycle.hasUnsavedEdits(draftID: draft.id))
            try await Task.sleep(for: .milliseconds(7))
            XCTAssertEqual(lifecycle.participantProfileIDs(draftID: draft.id), chosen)
            XCTAssertEqual(lifecycle.speakerHints(draftID: draft.id)?.maximumSpeakers, count)
        }
        XCTAssertEqual(chosen.count, 12)
        await lifecycle.flush(draftID: draft.id)
        XCTAssertFalse(lifecycle.hasUnsavedEdits(draftID: draft.id))
        XCTAssertEqual(try storedDraft(draft.id).participantProfileIDs, chosen)
    }

    // MARK: - Freezing

    func testStopKeepsTheLastEditAndRefusesEverythingAfterIt() async throws {
        let lifecycle = await makeLifecycle()
        let draft = await start(lifecycle)
        lifecycle.setMaximumSpeakers(draftID: draft.id, 4)
        lifecycle.setParticipantProfileIDs(draftID: draft.id, [sam])
        await lifecycle.captureStopped(sessionID: draft.recorderSessionID, reason: .user)

        lifecycle.setMaximumSpeakers(draftID: draft.id, 9)
        lifecycle.setParticipantProfileIDs(draftID: draft.id, [])
        lifecycle.applyCalendarDefaults(sessionID: draft.recorderSessionID, invitation)
        await lifecycle.flush(draftID: draft.id)
        expect(lifecycle, draft.id, maximum: 4, .person, participants: [sam], .person)
        XCTAssertEqual(try storedDraft(draft.id).speakerHints?.maximumSpeakers, 4)
        XCTAssertEqual(try storedDraft(draft.id).phase, .awaitingTranscription(.user))
    }

    /// Stop waits for queued saves; an edit arriving in that wait must be
    /// refused outright, not shown and then taken back.
    func testAnEditWhileStopWaitsForSavesIsRefused() async throws {
        let slow = MeetingDraftStore(directoryURL: draftsURL) { data, url in
            Thread.sleep(forTimeInterval: 0.05)
            try MeetingDraftStore.writePrivateFile(data, url)
        }
        let lifecycle = await MeetingDraftLifecycle(store: slow)
        let draft = await start(lifecycle)
        lifecycle.setMaximumSpeakers(draftID: draft.id, 4)
        let stop = Task { await lifecycle.captureStopped(sessionID: draft.recorderSessionID, reason: .user) }
        await Task.yield()
        XCTAssertEqual(lifecycle.drafts[draft.id]?.phase, .recording, "still waiting for the save")
        lifecycle.setMaximumSpeakers(draftID: draft.id, 9)
        XCTAssertEqual(lifecycle.speakerHints(draftID: draft.id)?.maximumSpeakers, 4)
        await stop.value
        XCTAssertEqual(try storedDraft(draft.id).speakerHints?.maximumSpeakers, 4)
    }

    func testAFailedCaptureFreezesToo() async {
        let lifecycle = await makeLifecycle()
        let draft = await start(lifecycle)
        lifecycle.setMaximumSpeakers(draftID: draft.id, 4)
        await lifecycle.captureFailed(sessionID: draft.recorderSessionID, message: "Disk")
        lifecycle.setMaximumSpeakers(draftID: draft.id, 9)
        lifecycle.applyCalendarDefaults(sessionID: draft.recorderSessionID, invitation)
        expect(lifecycle, draft.id, maximum: 4, .person, participants: [], .untouched)
    }

    func testAResultForTheFirstOfTwoRecordingsTouchesNeither() async {
        let lifecycle = await makeLifecycle()
        let first = await start(lifecycle)
        lifecycle.setMaximumSpeakers(draftID: first.id, 2)
        await lifecycle.captureStopped(sessionID: first.recorderSessionID, reason: .user)
        let second = await start(lifecycle)

        lifecycle.applyCalendarDefaults(sessionID: first.recorderSessionID, invitation)
        expect(lifecycle, first.id, maximum: 2, .person, participants: [], .untouched)
        expect(lifecycle, second.id, maximum: nil, .untouched, participants: [], .untouched)

        lifecycle.applyCalendarDefaults(sessionID: second.recorderSessionID, .init(participantProfileIDs: [sam], maximumSpeakers: 3))
        expect(lifecycle, first.id, maximum: 2, .person, participants: [], .untouched)
        expect(lifecycle, second.id, maximum: 3, .calendar, participants: [sam], .calendar)
        lifecycle.applyCalendarDefaults(sessionID: UUID(), invitation)
        expect(lifecycle, second.id, maximum: 3, .calendar, participants: [sam], .calendar)
    }

    func testAnInterruptedRecordingKeepsItsChoicesAndIsFrozenOnRelaunch() async {
        let lifecycle = await makeLifecycle()
        let draft = await start(lifecycle, exactSpeakerCount: 2)
        lifecycle.applyCalendarDefaults(sessionID: draft.recorderSessionID, invitation)
        lifecycle.setMaximumSpeakers(draftID: draft.id, 3)
        await lifecycle.flushAll()

        let relaunched = await makeLifecycle()
        expect(relaunched, draft.id, maximum: 3, .person, participants: [ana, ben], .calendar)
        XCTAssertEqual(relaunched.speakerHints(draftID: draft.id)?.exactCountFromSettings, 2)
        await relaunched.reconcile(sessions: [:], pendingRequests: [], runs: [], autoTranscribe: false, isLaunch: true)
        relaunched.setMaximumSpeakers(draftID: draft.id, 9)
        expect(relaunched, draft.id, maximum: 3, .person, participants: [ana, ben], .calendar)
    }

    func testARepeatedStartKeepsTheDraftsHints() async {
        let lifecycle = await makeLifecycle()
        let draft = await start(lifecycle, exactSpeakerCount: 2)
        lifecycle.setMaximumSpeakers(draftID: draft.id, 5)
        await lifecycle.flush(draftID: draft.id)
        await lifecycle.captureStarted(sessionID: draft.recorderSessionID, startedAt: Date(), title: nil, sessionName: "Again", exactSpeakerCount: 7)
        expect(lifecycle, draft.id, maximum: 5, .person, participants: [], .untouched)
        XCTAssertEqual(lifecycle.speakerHints(draftID: draft.id)?.exactCountFromSettings, 2)
    }

    // MARK: - Stored drafts

    func testALegacyDraftLoadsAndUsesTheCurrentSettingUntilAMaximumIsSet() async throws {
        var draft = MeetingDraft(recorderSessionID: UUID(), defaultTitle: "Old", participantProfileIDs: [ana])
        let json = try MeetingDraftStore.encode(draft)
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("speakerHints"))
        draft = try MeetingDraftStore.decode(json)
        XCTAssertNil(draft.speakerHints)

        draft.applyCalendarDefaults(invitation)
        XCTAssertEqual(draft.participantProfileIDs, [ana])
        draft.setParticipants([ben])
        XCTAssertTrue(draft.resolvedSpeakerCount(currentSetting: .known(2)) == (.known(2), nil))
        draft.setMaximumSpeakers(4)
        XCTAssertEqual(draft.speakerHints?.participantsOrigin, .person)
        XCTAssertTrue(draft.resolvedSpeakerCount(currentSetting: .known(2)) == (.upTo(4), .recording))
    }

    func testBadStoredHintsNeverCostTheDraftItsNotes() throws {
        let draft = MeetingDraft(
            recorderSessionID: UUID(), createdAt: Date(timeIntervalSince1970: 1_000), defaultTitle: "Notes", notes: [MeetingNote(text: "Keep me")],
            speakerHints: MeetingSpeakerHints(maximumSpeakers: 6, maximumOrigin: .calendar, participantsOrigin: .calendar, exactCountFromSettings: 2)
        )
        func decode(_ hints: Any) throws -> MeetingDraft {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: MeetingDraftStore.encode(draft)) as? [String: Any])
            object["speakerHints"] = hints
            return try MeetingDraftStore.decode(JSONSerialization.data(withJSONObject: object))
        }
        XCTAssertEqual(try MeetingDraftStore.decode(MeetingDraftStore.encode(draft)), draft)

        let unknown = try decode(["maximumSpeakers": 51, "maximumOrigin": "robot", "participantsOrigin": 3, "exactCountFromSettings": -1])
        XCTAssertEqual(unknown.notes.map(\.text), ["Keep me"])
        XCTAssertEqual(unknown.speakerHints, MeetingSpeakerHints(maximumOrigin: .person, participantsOrigin: .person))
        XCTAssertNil(try decode(["maximumSpeakers": 0, "maximumOrigin": "calendar"]).speakerHints?.maximumSpeakers)
        XCTAssertEqual(try decode("nonsense").notes.map(\.text), ["Keep me"])
    }

    // MARK: - Count and reruns

    func testTheCountComesFromThePersonThenTheRecordedSettingThenTheCalendar() {
        func resolve(_ hints: MeetingSpeakerHints?) -> (count: TranscriptionSpeakerCount, source: TranscriptionSpeakerCountSource?) {
            // Settings changed to 9 during the meeting.
            MeetingDraft(recorderSessionID: UUID(), defaultTitle: "", speakerHints: hints).resolvedSpeakerCount(currentSetting: .known(9))
        }
        XCTAssertTrue(resolve(nil) == (.known(9), nil))
        XCTAssertTrue(resolve(.init(maximumSpeakers: 3, maximumOrigin: .person, exactCountFromSettings: 2)) == (.upTo(3), .recording))
        XCTAssertTrue(resolve(.init(maximumOrigin: .person, exactCountFromSettings: 2)) == (.automatic, .recording))
        XCTAssertTrue(resolve(.init(maximumSpeakers: 6, maximumOrigin: .calendar, exactCountFromSettings: 2)) == (.known(2), nil))
        XCTAssertTrue(resolve(.init(maximumSpeakers: 6, maximumOrigin: .calendar)) == (.upTo(6), .recording))
        XCTAssertTrue(resolve(.init()) == (.automatic, nil))
    }

    /// Auto-transcribe off: the recording waits, then Transcribe Now is
    /// pressed. What gets published is what was on screen at Stop.
    func testTranscribeNowPublishesTheFrozenChoicesEachTime() async {
        let lifecycle = await makeLifecycle()
        let draft = await start(lifecycle)
        lifecycle.setMaximumSpeakers(draftID: draft.id, 3)
        lifecycle.setParticipantProfileIDs(draftID: draft.id, [sam])
        await lifecycle.captureStopped(sessionID: draft.recorderSessionID, reason: .user)

        var published: [MeetingDraft] = []
        lifecycle.sessionDirectory = { [root] _ in root }
        lifecycle.publishHandoff = { [weak lifecycle] _, id in
            if let draft = lifecycle?.drafts[id] { published.append(draft) }
            return nil
        }
        for _ in 0 ..< 2 {
            let failure = await lifecycle.transcribeNow(draftID: draft.id)
            XCTAssertNil(failure)
            lifecycle.setMaximumSpeakers(draftID: draft.id, 8)
            lifecycle.setParticipantProfileIDs(draftID: draft.id, [])
        }
        XCTAssertEqual(published.count, 2)
        for draft in published {
            XCTAssertTrue(draft.resolvedSpeakerCount(currentSetting: .known(9)) == (.upTo(3), .recording))
            XCTAssertEqual(draft.participantProfileIDs, [sam])
        }
    }

    func testRerunsKeepACountChosenForTheMeeting() async throws {
        let (coordinator, store) = try makeCoordinator()
        func request(_ name: String, _ count: TranscriptionSpeakerCount, _ source: TranscriptionSpeakerCountSource?) throws -> TranscriptionRequest {
            let url = root.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            return TranscriptionRequest(sourceURL: url, speakerCount: count, modelProfileID: "default", participantProfileIDs: [sam], speakerCountSource: source)
        }
        func check(_ job: TranscriptionJob, _ count: TranscriptionSpeakerCount, _ source: TranscriptionSpeakerCountSource?, line: UInt = #line) {
            XCTAssertEqual(job.request.speakerCount, count, line: line)
            XCTAssertEqual(job.request.speakerCountSource, source, line: line)
            XCTAssertEqual(job.request.participantProfileIDs, [sam], line: line)
        }
        let recorded = try await coordinator.enqueue(request("recorded", .upTo(3), .recording))
        // A relaunch picks the queued job up as it was saved.
        let relaunched = try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: store), stageRunner: IdleRunner())
        let recovered = await relaunched.job(id: recorded.id)
        check(try XCTUnwrap(recovered), .upTo(3), .recording)
        check(try await coordinator.retry(jobID: recorded.id), .upTo(3), .recording)
        check(try await coordinator.retranscribe(recorded, modelProfileID: "new", speakerCount: .known(9)), .upTo(3), .recording)

        let reprocessed = try await coordinator.reprocess(recorded, speakerCount: .automatic)
        check(reprocessed, .automatic, .rerun)
        check(try await coordinator.retranscribe(reprocessed, modelProfileID: "new", speakerCount: .known(9)), .automatic, .rerun)

        let legacy = try await coordinator.enqueue(request("legacy", .known(2), nil))
        XCTAssertFalse(try String(contentsOf: legacy.jobFileURL, encoding: .utf8).contains("speakerCountSource"))
        check(try await coordinator.retranscribe(legacy, modelProfileID: "new", speakerCount: .known(9)), .known(9), nil)
    }

    func testTheSourceOfACountDoesNotChangeTheRunsConfiguration() async throws {
        let (coordinator, _) = try makeCoordinator()
        let url = root.appendingPathComponent("same")
        try Data("same".utf8).write(to: url)
        let plain = try await coordinator.enqueue(.init(sourceURL: url, speakerCount: .upTo(3), modelProfileID: "default"))
        let sourced = try await coordinator.enqueue(.init(sourceURL: url, speakerCount: .upTo(3), modelProfileID: "default", speakerCountSource: .recording))
        XCTAssertEqual(plain.configurationFingerprint, sourced.configurationFingerprint)
    }

    // MARK: - Helpers

    private func makeLifecycle() async -> MeetingDraftLifecycle {
        await MeetingDraftLifecycle(store: MeetingDraftStore(directoryURL: draftsURL))
    }

    private func makeCoordinator() throws -> (TranscriptionCoordinator, URL) {
        let store = root.appendingPathComponent("store", isDirectory: true)
        return (try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: store), stageRunner: IdleRunner()), store)
    }

    private func start(_ lifecycle: MeetingDraftLifecycle, exactSpeakerCount: Int? = nil) async -> MeetingDraft {
        await lifecycle.captureStarted(
            sessionID: UUID(), startedAt: Date(), title: nil, sessionName: "Meeting", exactSpeakerCount: exactSpeakerCount
        )
    }

    private func storedDraft(_ id: UUID) throws -> MeetingDraft {
        try MeetingDraftStore.decode(Data(contentsOf: draftsURL.appending(path: "\(id.uuidString).json")))
    }

    private func expect(
        _ lifecycle: MeetingDraftLifecycle, _ id: UUID,
        maximum: Int?, _ maximumOrigin: MeetingHintOrigin,
        participants: [UUID], _ participantsOrigin: MeetingHintOrigin,
        line: UInt = #line
    ) {
        let hints = lifecycle.speakerHints(draftID: id)
        XCTAssertEqual(hints?.maximumSpeakers, maximum, line: line)
        XCTAssertEqual(hints?.maximumOrigin, maximumOrigin, line: line)
        XCTAssertEqual(lifecycle.participantProfileIDs(draftID: id), participants, line: line)
        XCTAssertEqual(hints?.participantsOrigin, participantsOrigin, line: line)
    }
}

private struct IdleRunner: TranscriptionStageRunning {
    func run(stage: TranscriptionJobState, job: TranscriptionJob) async throws -> TranscriptionStageOutput { .init() }
}
