import Foundation
import ScribeAppCore
import Speakers
import XCTest
@testable import Transcription

/// Participants chosen in a recording's header: kept in the meeting's draft,
/// carried by its transcription request into the job, and kept on reruns.
@MainActor
final class MeetingParticipantsTests: XCTestCase {
    private var root: URL!
    private var storeURL: URL!
    private let ana = SpeakerPersonRef(profileID: UUID(), displayName: "Ana")
    private let ben = SpeakerPersonRef(profileID: UUID(), displayName: "Ben")
    private let cleo = SpeakerPersonRef(profileID: UUID(), displayName: "Cleo")
    private let dev = SpeakerPersonRef(profileID: UUID(), displayName: "Dev")

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Scribe Participants \(UUID().uuidString)", isDirectory: true)
        storeURL = root.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    // MARK: - Request contract

    func testAnEmptyChoiceEncodesLikeARequestFromBeforeParticipants() throws {
        let source = root.appendingPathComponent("final.m4a")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let none = TranscriptionRequest(sourceURL: source, modelProfileID: "default", participantProfileIDs: [])
        XCTAssertNil(none.participantProfileIDs)
        let json = String(decoding: try encoder.encode(none), as: UTF8.self)
        XCTAssertFalse(json.contains("participantProfileIDs"), "no key, exactly as before hints existed")
        XCTAssertNil(try decoder.decode(TranscriptionRequest.self, from: Data(json.utf8)).participantProfileIDs)
        XCTAssertEqual(none, TranscriptionRequest(requestID: none.requestID, sourceURL: source, modelProfileID: "default"))

        let chosen = TranscriptionRequest(
            sourceURL: source,
            modelProfileID: "default",
            participantProfileIDs: [ben.profileID, ana.profileID, ben.profileID]
        )
        XCTAssertEqual(chosen.participantProfileIDs, [ben.profileID, ana.profileID], "distinct, in the order chosen")
        XCTAssertEqual(try decoder.decode(TranscriptionRequest.self, from: encoder.encode(chosen)).participantProfileIDs, chosen.participantProfileIDs)
    }

    // MARK: - Draft

    func testParticipantsAreChosenAndRemovedWhileRecordingAndSurviveARelaunch() async throws {
        let draftsURL = root.appendingPathComponent("drafts", isDirectory: true)
        let lifecycle = await MeetingDraftLifecycle(store: MeetingDraftStore(directoryURL: draftsURL), transcriptStore: TranscriptStore(storeDirectoryURL: storeURL))
        let draft = await lifecycle.captureStarted(sessionID: UUID(), startedAt: Date(), title: nil, sessionName: "Standup")
        XCTAssertEqual(lifecycle.participantProfileIDs(draftID: draft.id), [], "nobody until chosen")

        lifecycle.setParticipantProfileIDs(draftID: draft.id, [ana.profileID, ben.profileID])
        XCTAssertEqual(lifecycle.participantProfileIDs(draftID: draft.id), [ana.profileID, ben.profileID], "applied to the mirror at once")
        lifecycle.setParticipantProfileIDs(draftID: draft.id, [ben.profileID])
        await lifecycle.flush(draftID: draft.id)
        XCTAssertEqual(lifecycle.participantProfileIDs(draftID: draft.id), [ben.profileID], "a flush does not adopt an older copy")

        let relaunched = await MeetingDraftLifecycle(store: MeetingDraftStore(directoryURL: draftsURL), transcriptStore: TranscriptStore(storeDirectoryURL: storeURL))
        XCTAssertEqual(relaunched.participantProfileIDs(draftID: draft.id), [ben.profileID])

        lifecycle.setParticipantProfileIDs(draftID: draft.id, [])
        await lifecycle.flush(draftID: draft.id)
        XCTAssertNil(lifecycle.drafts[draft.id]?.participantProfileIDs, "removing everyone stores no hint")
    }

    func testALegacyDraftWithoutParticipantsStillDecodes() throws {
        let draft = MeetingDraft(recorderSessionID: UUID(), defaultTitle: "Old")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let json = try encoder.encode(draft)
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("participantProfileIDs"))
        XCTAssertNil(try decoder.decode(MeetingDraft.self, from: json).participantProfileIDs)
    }

    // MARK: - End to end

    /// Choose and remove people in the header while recording, hand the
    /// recording off the way the host does, and check the job and its reruns
    /// carry exactly the final choice; a change after the handoff is refused.
    func testTheHeaderChoiceReachesTheJobAndItsReruns() async throws {
        let lifecycle = await MeetingDraftLifecycle(
            store: MeetingDraftStore(directoryURL: root.appendingPathComponent("drafts", isDirectory: true)),
            transcriptStore: TranscriptStore(storeDirectoryURL: storeURL)
        )
        let session = UUID()
        let draft = await lifecycle.captureStarted(sessionID: session, startedAt: Date(), title: nil, sessionName: "Planning")
        let directory = VoiceDirectory(matchable: [cleo, ana, ben], everyone: [ana, ben, cleo, dev])
        let viewModel = TranscriptViewModel(files: recordingRows(lifecycle), playback: SilentPlayback(), directory: directory, draftEditor: lifecycle)
        let row = try XCTUnwrap(viewModel.files.first { $0.draft?.id == draft.id })
        XCTAssertTrue(viewModel.canChooseParticipants(for: row))

        await viewModel.loadParticipantCandidates()
        XCTAssertEqual(viewModel.participantCandidates?.map(\.person), [ana, ben, cleo, dev], "every saved profile, by name")
        XCTAssertEqual(viewModel.participantCandidates?.map(\.voice), [.usable, .usable, .usable, .noSavedVoice])
        XCTAssertEqual(MeetingParticipantPicker.names(of: viewModel.participants(draftID: draft.id)), "Participants")
        XCTAssertNil(MeetingParticipantPicker.overflow(of: viewModel.participants(draftID: draft.id)))

        viewModel.setParticipant(ana, isSelected: true, draftID: draft.id)
        viewModel.setParticipant(cleo, isSelected: true, draftID: draft.id)
        viewModel.setParticipant(ben, isSelected: true, draftID: draft.id)
        viewModel.setParticipant(ben, isSelected: true, draftID: draft.id)
        XCTAssertEqual(viewModel.participants(draftID: draft.id), [ana, cleo, ben])
        XCTAssertEqual(MeetingParticipantPicker.names(of: viewModel.participants(draftID: draft.id)), "Ana, Cleo")
        XCTAssertEqual(MeetingParticipantPicker.overflow(of: viewModel.participants(draftID: draft.id)), "+1")
        viewModel.setParticipant(ana, isSelected: false, draftID: draft.id)
        XCTAssertEqual(viewModel.participants(draftID: draft.id), [cleo, ben])
        XCTAssertEqual(MeetingParticipantPicker.names(of: viewModel.participants(draftID: draft.id)), "Cleo, Ben")
        XCTAssertNil(MeetingParticipantPicker.overflow(of: viewModel.participants(draftID: draft.id)))

        // Stop, then the host's handoff: participants read from the draft.
        await lifecycle.captureStopped(sessionID: session, reason: .user)
        await lifecycle.flush(draftID: draft.id)
        let source = try writeAudio("session/final.m4a")
        let request = TranscriptionRequest(
            requestID: TranscriptionRequest.recorderRequestID(forSession: session),
            sourceURL: source,
            modelProfileID: "default",
            draftID: draft.id,
            participantProfileIDs: lifecycle.participantProfileIDs(draftID: draft.id)
        )
        let coordinator = try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: storeURL), stageRunner: NoopRunner())
        let job = try await coordinator.enqueue(request)
        XCTAssertEqual(job.request.participantProfileIDs, [cleo.profileID, ben.profileID])
        await lifecycle.jobQueued(job)

        // The run took its hints; the draft no longer changes.
        lifecycle.setParticipantProfileIDs(draftID: draft.id, [dev.profileID])
        XCTAssertEqual(lifecycle.participantProfileIDs(draftID: draft.id), [cleo.profileID, ben.profileID])

        await coordinator.runPending()
        let stored = try XCTUnwrap(TranscriptStore(storeDirectoryURL: storeURL).run(withRunID: job.runID)?.job)
        XCTAssertEqual(stored.request.participantProfileIDs, [cleo.profileID, ben.profileID], "persisted in job.json")

        let reprocessed = try await coordinator.reprocess(stored, speakerCount: .known(3))
        XCTAssertEqual(reprocessed.request.participantProfileIDs, [cleo.profileID, ben.profileID])
        let retranscribed = try await coordinator.retranscribe(stored, modelProfileID: "default", speakerCount: .automatic)
        XCTAssertEqual(retranscribed.request.participantProfileIDs, [cleo.profileID, ben.profileID])
        let retried = try await coordinator.retry(jobID: reprocessed.id)
        XCTAssertEqual(retried.request.participantProfileIDs, [cleo.profileID, ben.profileID])
    }

    func testAnEmptyChoiceLeavesTheJobWithoutHints() async throws {
        let lifecycle = await MeetingDraftLifecycle(
            store: MeetingDraftStore(directoryURL: root.appendingPathComponent("drafts", isDirectory: true)),
            transcriptStore: TranscriptStore(storeDirectoryURL: storeURL)
        )
        let session = UUID()
        let draft = await lifecycle.captureStarted(sessionID: session, startedAt: Date(), title: nil, sessionName: "Solo")
        await lifecycle.captureStopped(sessionID: session, reason: .user)
        let request = TranscriptionRequest(
            sourceURL: try writeAudio("solo/final.m4a"),
            modelProfileID: "default",
            draftID: draft.id,
            participantProfileIDs: lifecycle.participantProfileIDs(draftID: draft.id)
        )
        let coordinator = try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: storeURL), stageRunner: NoopRunner())
        let job = try await coordinator.enqueue(request)
        XCTAssertNil(job.request.participantProfileIDs)
        let reprocessed = try await coordinator.reprocess(job, speakerCount: .automatic)
        XCTAssertNil(reprocessed.request.participantProfileIDs)
    }

    // MARK: - Picker

    func testThePickerIsOfferedOnlyWhileRecordingAndListsProfilesWithoutSavedVoices() async throws {
        let lifecycle = await MeetingDraftLifecycle(
            store: MeetingDraftStore(directoryURL: root.appendingPathComponent("drafts", isDirectory: true)),
            transcriptStore: TranscriptStore(storeDirectoryURL: storeURL)
        )
        let session = UUID()
        let draft = await lifecycle.captureStarted(sessionID: session, startedAt: Date(), title: nil, sessionName: "Review")

        // No speaker library connected: no picker, but still a maximum.
        let unconnected = TranscriptViewModel(files: recordingRows(lifecycle), playback: SilentPlayback(), draftEditor: lifecycle)
        XCTAssertFalse(unconnected.canChooseParticipants(for: try XCTUnwrap(unconnected.files.first)))
        XCTAssertTrue(unconnected.canEditSpeakerHints(for: try XCTUnwrap(unconnected.files.first)))

        // An empty library lists nobody.
        let empty = TranscriptViewModel(files: recordingRows(lifecycle), playback: SilentPlayback(), directory: VoiceDirectory(matchable: [], everyone: []), draftEditor: lifecycle)
        XCTAssertNil(empty.participantCandidates, "not read yet")
        await empty.loadParticipantCandidates()
        XCTAssertEqual(empty.participantCandidates, [])

        // People without a usable voice are listed, after those with one;
        // whoever was chosen when the list opened leads it.
        let viewModel = TranscriptViewModel(files: recordingRows(lifecycle), playback: SilentPlayback(), directory: VoiceDirectory(matchable: [cleo], everyone: [ana, ben, cleo]), draftEditor: lifecycle)
        await viewModel.loadParticipantCandidates()
        let candidates = try XCTUnwrap(viewModel.participantCandidates)
        XCTAssertEqual(MeetingParticipantChecklist.listed(candidates, leading: []).map(\.person), [cleo, ana, ben])
        XCTAssertEqual(MeetingParticipantChecklist.listed(candidates, leading: [ben.profileID]).map(\.person), [ben, cleo, ana])

        // Someone deleted from the library drops out of the names, not the draft.
        lifecycle.setParticipantProfileIDs(draftID: draft.id, [ben.profileID, dev.profileID])
        viewModel.participantRevision &+= 1
        XCTAssertEqual(viewModel.participants(draftID: draft.id), [ben])
        XCTAssertEqual(viewModel.participantProfileIDs(draftID: draft.id), [ben.profileID, dev.profileID])

        await lifecycle.captureStopped(sessionID: session, reason: .user)
        let stopped = TranscriptViewModel(files: recordingRows(lifecycle), playback: SilentPlayback(), directory: VoiceDirectory(matchable: [ana], everyone: [ana]), draftEditor: lifecycle)
        XCTAssertFalse(stopped.canChooseParticipants(for: try XCTUnwrap(stopped.files.first)), "only while recording")
    }

    // MARK: - Maximum

    func testTheMaximumSaysWhereItsNumberCameFrom() {
        func state(_ hints: MeetingSpeakerHints?) -> MaximumSpeakersState { MaximumSpeakersState(hints: hints) }
        let untouched = state(MeetingSpeakerHints())
        XCTAssertEqual([untouched.title, untouched.note], ["Automatic", "Scribe decides how many voices it hears."])
        XCTAssertEqual(untouched.mode, .automatic)
        XCTAssertEqual(state(nil), untouched)
        let calendar = state(MeetingSpeakerHints(maximumSpeakers: 6, maximumOrigin: .calendar))
        XCTAssertEqual([calendar.title, calendar.note], ["Up to 6", "From the calendar invitation: 6 people."])
        let person = state(MeetingSpeakerHints(maximumSpeakers: 5, maximumOrigin: .person, exactCountFromSettings: 2))
        XCTAssertEqual([person.title, person.note], ["Up to 5", "Set for this recording."])
        let cleared = state(MeetingSpeakerHints(maximumOrigin: .person, exactCountFromSettings: 2))
        XCTAssertEqual([cleared.title, cleared.note], ["Automatic", "Set for this recording."])
        let exact = state(MeetingSpeakerHints(maximumSpeakers: 6, maximumOrigin: .calendar, exactCountFromSettings: 2))
        XCTAssertEqual(exact.title, "Exactly 2")
        XCTAssertEqual(exact.note, "From Settings. Choose a value here to change this recording only.")
        XCTAssertNil(exact.mode)
    }

    func testALowMaximumIsExplainedAndTypedValuesAreValidated() {
        let three = MaximumSpeakersState(hints: MeetingSpeakerHints(maximumSpeakers: 3, maximumOrigin: .person))
        XCTAssertNil(three.lowCountWarning(listed: 3))
        XCTAssertEqual(three.lowCountWarning(listed: 5), "You listed 5 people. If more than 3 speak, Scribe will merge some voices.")
        XCTAssertNil(MaximumSpeakersState(hints: nil).lowCountWarning(listed: 9))
        XCTAssertEqual(MaximumSpeakersState.parse(" 50 "), 50)
        for bad in ["", "0", "51", "-2", "2.5", "six"] { XCTAssertNil(MaximumSpeakersState.parse(bad), bad) }
        XCTAssertEqual(MaximumSpeakersState.invalidMessage, "Enter a number from 1 to 50.")
    }

    func testTheMaximumAndParticipantsAreEditedAndClearedIndependently() async throws {
        let lifecycle = await MeetingDraftLifecycle(
            store: MeetingDraftStore(directoryURL: root.appendingPathComponent("drafts", isDirectory: true)),
            transcriptStore: TranscriptStore(storeDirectoryURL: storeURL)
        )
        let draft = await lifecycle.captureStarted(sessionID: UUID(), startedAt: Date(), title: nil, sessionName: "Sync")
        let directory = VoiceDirectory(matchable: [ana], everyone: [ana, ben, cleo])
        let viewModel = TranscriptViewModel(files: recordingRows(lifecycle), playback: SilentPlayback(), directory: directory, draftEditor: lifecycle)
        await viewModel.loadParticipantCandidates()
        XCTAssertEqual(viewModel.startingMaximum(draftID: draft.id), 2)

        for person in [ana, ben, cleo] { viewModel.setParticipant(person, isSelected: true, draftID: draft.id) }
        XCTAssertEqual(viewModel.startingMaximum(draftID: draft.id), 3)
        viewModel.setMaximumSpeakers(2, draftID: draft.id)
        XCTAssertEqual(viewModel.participants(draftID: draft.id), [ana, ben, cleo], "more names than the maximum are kept")

        viewModel.setMaximumSpeakers(nil, draftID: draft.id)
        XCTAssertNil(viewModel.speakerHints(draftID: draft.id)?.maximumSpeakers)
        XCTAssertEqual(viewModel.participants(draftID: draft.id).count, 3)
        XCTAssertEqual(viewModel.startingMaximum(draftID: draft.id), 2, "the number it held before Automatic")

        viewModel.setMaximumSpeakers(7, draftID: draft.id)
        for person in [ana, ben, cleo] { viewModel.setParticipant(person, isSelected: false, draftID: draft.id) }
        XCTAssertEqual(viewModel.participants(draftID: draft.id), [])
        XCTAssertEqual(viewModel.speakerHints(draftID: draft.id)?.maximumSpeakers, 7)
        XCTAssertEqual(viewModel.speakerHints(draftID: draft.id)?.participantsOrigin, .person)
    }

    // MARK: - Helpers

    private func recordingRows(_ lifecycle: MeetingDraftLifecycle) -> [TranscriptReviewFile] {
        MeetingDraftReviewMerger.files(
            drafts: lifecycle.allDrafts,
            saveStates: lifecycle.saveStates,
            runs: TranscriptStore(storeDirectoryURL: storeURL).runs(),
            environment: .init(live: lifecycle.liveCapture)
        )
    }

    private func writeAudio(_ path: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("audio \(path)".utf8).write(to: url)
        return url
    }
}

private struct VoiceDirectory: TranscriptSpeakerDirectory {
    let matchable: [SpeakerPersonRef]
    let everyone: [SpeakerPersonRef]

    func people() async throws -> [SpeakerPersonRef] { everyone }
    func participantCandidates() async throws -> [TranscriptParticipantCandidate] {
        everyone.map { TranscriptParticipantCandidate(person: $0, voice: matchable.contains($0) ? .usable : .noSavedVoice) }
    }
    func createPerson(named name: String) async throws -> SpeakerPersonRef { SpeakerPersonRef(profileID: UUID(), displayName: name) }
    func enroll(_ request: SpeakerEnrollmentRequest) async throws -> SpeakerEnrollmentResult {
        throw CocoaError(.featureUnsupported)
    }
}

private struct NoopRunner: TranscriptionStageRunning {
    func run(stage: TranscriptionJobState, job: TranscriptionJob) async throws -> TranscriptionStageOutput { .init() }
}

@MainActor
private final class SilentPlayback: TranscriptPlaybackSeeking {
    func load(sourceSnapshotURL: URL) {}
    func seek(toMilliseconds milliseconds: Int) {}
}
