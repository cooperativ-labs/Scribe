import Foundation
@testable import Platform
import ScribeAppCore
import Speakers
@testable import Transcription
import XCTest

private let marker = "calendar-probe@example.invalid"

extension WorkerIntegrationTests {
    @MainActor
    func testCalendarWorkflowThroughDelayedTranscriptionAndRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try SpeakerProfileStore(directoryURL: directory.appending(path: "library"))
        let ana = try await library.createProfile(.init(displayName: "Ana")).id
        let sam = try await library.createProfile(.init(displayName: "Sam")).id
        let format = SpeakerPinnedEmbeddingFormat.self
        _ = try await library.setCurrentEmbeddingModel(format.model)
        for (person, vector) in [(ana, [Float(1), 0, 0]), (sam, [Float(0), 1, 0])] {
            _ = try await library.addSignature(profileID: person, draft: .init(
                embeddingVector: vector, embeddingModel: format.model,
                preprocessingVersion: format.preprocessingVersion, normalizationVersion: format.normalizationVersion,
                transformVersion: format.transformVersion, usableSpeechDuration: 20,
                enrollmentSourceID: person.uuidString, selectedTimeRanges: [.init(startMs: 0, endMs: 20_000)]
            ))
        }
        try await library.addEmailAddress(profileID: ana, address: marker)
        try await library.addEmailAddress(profileID: ana, address: "alias@example.invalid")
        let defaults = await MeetingCalendarDefaults.resolve(invitees: [
            CalendarInvitee(address: marker.uppercased()), CalendarInvitee(address: "alias@example.invalid"),
            CalendarInvitee(address: "guest@example.invalid"), CalendarInvitee(kind: .room)
        ]) { try await library.profileIDs(forAddressKeys: $0) }
        XCTAssertEqual(defaults, .init(participantProfileIDs: [ana], maximumSpeakers: 2))
        let audio = directory.appending(path: "meeting.wav")
        try Data("scripted audio".utf8).write(to: audio)
        let embeddings = [[Float(1), 0, 0], [Float(0), 0, 1]].enumerated().map { index, vector in
            WorkerSpeakerEmbeddingRecord(speakerID: "speaker_\(index + 1)", vector: vector,
                modelID: format.modelID, modelRevision: format.modelRevision,
                preprocessingVersion: format.preprocessingVersion, normalizationVersion: format.normalizationVersion)
        }
        let runner = ScriptedWorkerStageRunner(
            hostStageRunner: TranscriptAssemblyStageRunner(speakerLibrary: library), embeddings: embeddings)
        for (scenario, expected) in [("aliases", [ana]), ("cleared", []), ("offline", [sam])] {
            let folder = directory.appending(path: scenario)
            let request = try await recordedRequest(folder, audio: audio, defaults: scenario == "offline" ? nil : defaults) {
                lifecycle, id in
                if scenario == "cleared" { lifecycle.setParticipantProfileIDs(draftID: id, []) }
                if scenario == "offline" {
                    lifecycle.setMaximumSpeakers(draftID: id, 3)
                    lifecycle.setParticipantProfileIDs(draftID: id, [sam])
                }
            }
            let maximum = scenario == "offline" ? 3 : 2
            XCTAssertEqual(request.speakerCount, .upTo(maximum))
            XCTAssertEqual(request.participantProfileIDs ?? [], expected)
            let transcript = try await complete(request, in: folder, runner: runner, retry: scenario == "offline")
            XCTAssertEqual(transcript.processingOptions["speaker_count"], .object(["up_to": .number(Double(maximum))]))
            XCTAssertEqual(transcript.speakers.map(\.profileID), [ana.uuidString, nil])
        }
    }

    /// Scripts/test-meeting-speakers.sh supplies independent reference clips
    /// and fixed slots in known speaking order. The fifth speaker has no profile.
    @MainActor
    func testFiveSpeaking() async throws {
        guard let path = ProcessInfo.processInfo.environment["SCRIBE_SPEAKER_FIXTURE"] else {
            throw XCTSkip("Run bash Scripts/test-meeting-speakers.sh with local models")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let library = try SpeakerProfileStore(directoryURL: directory.appending(path: "library"))
        let format = SpeakerPinnedEmbeddingFormat.self
        _ = try await library.setCurrentEmbeddingModel(format.model)
        struct Reference: Decodable { let embeddings: [WorkerSpeakerEmbeddingRecord] }
        var profiles: [Int: UUID] = [:]
        for i in [0, 1, 2, 3, 5] {
            let data = try Data(contentsOf: directory.appending(path: "\(i).json"))
            let references = try JSONDecoder().decode(Reference.self, from: data).embeddings
            XCTAssertEqual(references.count, 1)
            let reference = try XCTUnwrap(references.first)
            let id = try await library.createProfile(.init(displayName: "Person \(i)")).id
            profiles[i] = id
            _ = try await library.addSignature(profileID: id, draft: .init(
                embeddingVector: reference.vector, embeddingModel: format.model,
                preprocessingVersion: format.preprocessingVersion, normalizationVersion: format.normalizationVersion,
                transformVersion: format.transformVersion, usableSpeechDuration: 10,
                enrollmentSourceID: "reference-\(i)", selectedTimeRanges: [.init(startMs: 0, endMs: 10_000)]
            ))
        }
        try await library.addEmailAddress(profileID: XCTUnwrap(profiles[0]), address: marker)
        try await library.addEmailAddress(profileID: XCTUnwrap(profiles[5]), address: "silent@example.invalid")
        let invitees = [marker, "silent@example.invalid", "b@example.invalid", "c@example.invalid",
                        "d@example.invalid", "guest@example.invalid"].map { CalendarInvitee(address: $0) }
        let defaults = await MeetingCalendarDefaults.resolve(invitees: invitees) {
            try await library.profileIDs(forAddressKeys: $0)
        }
        XCTAssertEqual(defaults, .init(participantProfileIDs: [0, 5].compactMap { profiles[$0] }, maximumSpeakers: 6))

        let scenario = try XCTUnwrap(ProcessInfo.processInfo.environment["SCRIBE_SPEAKER_CASE"])
        let slot = scenario == "long" ? 30 : 15
        var baselineWrong = 0
        var baseline: [String?] = []
        for hinted in [false, true] {
            let folder = directory.appending(path: hinted ? "hinted" : "automatic")
            let request = try await recordedRequest(folder, audio: directory.appending(path: "meeting.wav"),
                                                    defaults: hinted ? defaults : nil)
            XCTAssertEqual(request.speakerCount, hinted ? .upTo(6) : .automatic)
            XCTAssertEqual(request.participantProfileIDs ?? [], hinted ? defaults.participantProfileIDs : [])
            let runner = WorkerStageRunner(configuration: .init(installation: try installation()),
                                           hostStageRunner: TranscriptAssemblyStageRunner(speakerLibrary: library))
            let transcript = try await complete(request, in: folder, runner: runner)
            await runner.shutdown()
            var correct = 0, wrong = 0
            for i in 0..<5 {
                var ids = Set<String>()
                for round in 0..<(scenario == "distinct" ? 3 : 1) {
                    let position = i + round * 5
                    let segments = transcript.segments.filter { ($0.startMs + $0.endMs) / (slot * 2000) == position }
                    let speakers = segments.compactMap(\.speakerID)
                    XCTAssertFalse(speakers.isEmpty, "Missing speech in slot \(position)")
                    ids.formUnion(speakers)
                }
                if scenario == "distinct" { XCTAssertEqual(ids.count, 1, "Slot \(i)") }
                let names = transcript.speakers.filter { ids.contains($0.id) }.compactMap(\.profileID)
                XCTAssertFalse(names.contains(profiles[5]?.uuidString ?? ""), "Silent participant")
                if i == 4 { XCTAssertTrue(names.isEmpty, "Unenrolled guest") }
                // A split slot with any false assignment counts as one wrong voice.
                if names.contains(where: { $0 != profiles[i]?.uuidString }) { wrong += 1 }
                else if !names.isEmpty { correct += 1 }
            }
            print("\(scenario) hinted=\(hinted) speakers=\(transcript.speakers.count) correct=\(correct) incorrect=\(wrong) unnamed=\(5-correct-wrong)")
            let assignments = transcript.segments.map(\.speakerID)
            if hinted {
                XCTAssertEqual(assignments, baseline)
                XCTAssertLessThanOrEqual(wrong, baselineWrong)
            } else {
                baseline = assignments
                baselineWrong = wrong
            }
            XCTAssertLessThanOrEqual(transcript.speakers.count, 5)
            if scenario == "distinct" {
                XCTAssertEqual(transcript.speakers.count, 5)
                XCTAssertEqual(wrong, 0)
                XCTAssertGreaterThan(correct, 0)
            }
        }
    }

    @MainActor
    private func recordedRequest(_ directory: URL, audio: URL, defaults: MeetingCalendarDefaults?,
                                 edit: (MeetingDraftLifecycle, UUID) -> Void = { _, _ in }) async throws -> TranscriptionRequest {
        let drafts = directory.appending(path: "drafts")
        let lifecycle = await MeetingDraftLifecycle(store: MeetingDraftStore(directoryURL: drafts))
        let session = UUID()
        let draft = await lifecycle.captureStarted(sessionID: session, startedAt: Date(), title: nil, sessionName: "Meeting")
        edit(lifecycle, draft.id)
        if let defaults { lifecycle.applyCalendarDefaults(sessionID: session, defaults) }
        await lifecycle.captureStopped(sessionID: session, reason: .user)
        lifecycle.setMaximumSpeakers(draftID: draft.id, 9)
        lifecycle.setParticipantProfileIDs(draftID: draft.id, [])
        lifecycle.sessionDirectory = { _ in directory }
        var published: UUID?
        lifecycle.publishHandoff = { _, id in published = id; return nil }
        let failure = await lifecycle.transcribeNow(draftID: draft.id)
        XCTAssertNil(failure)
        XCTAssertEqual(published, draft.id)
        let bytes = try Data(contentsOf: drafts.appending(path: "\(draft.id).json"))
        XCTAssertNil(bytes.range(of: Data(marker.utf8)))
        let frozen = try MeetingDraftStore.decode(bytes)
        let resolved = frozen.resolvedSpeakerCount(currentSetting: .known(9))
        let request = TranscriptionRequest(sourceURL: audio, speakerCount: resolved.count,
            modelProfileID: MeetingAttributionPolicy.profileID, draftID: draft.id,
            participantProfileIDs: frozen.participantProfileIDs, speakerCountSource: resolved.source)
        let encoded = try JSONEncoder().encode(request)
        XCTAssertNil(encoded.range(of: Data(marker.utf8)))
        return try JSONDecoder().decode(TranscriptionRequest.self, from: encoded)
    }

    @MainActor
    private func complete(_ request: TranscriptionRequest, in directory: URL,
                          runner: any TranscriptionStageRunning, retry: Bool = false) async throws -> CanonicalTranscript {
        let store = directory.appending(path: "store")
        let stages: any TranscriptionStageRunning = retry ? FailFirstTranscription(runner) : runner
        let coordinator = try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: store), stageRunner: stages)
        var job = try await coordinator.enqueue(request)
        if retry {
            await coordinator.runPending()
            let failed = await coordinator.job(id: job.id)
            XCTAssertEqual(failed?.state, .failed)
            job = try await coordinator.retry(jobID: job.id)
            XCTAssertNotNil(job.checkpoints[.preparing])
        }
        XCTAssertEqual(job.request.speakerCount, request.speakerCount)
        XCTAssertEqual(job.request.participantProfileIDs, request.participantProfileIDs)
        await coordinator.runPending()
        let final = await coordinator.job(id: job.id)
        XCTAssertEqual(final?.state, .complete, "\(String(describing: final?.failure))")
        let transcript = try XCTUnwrap(TranscriptStore(storeDirectoryURL: store).run(withRunID: job.runID)?.transcript)
        let address = Data(marker.utf8)
        XCTAssertNil(try Data(contentsOf: job.jobFileURL).range(of: address))
        for format in TranscriptExportFormat.allCases {
            XCTAssertNil(try TranscriptExporter.export(transcript, as: format).range(of: address))
        }
        let handoff = TranscriptAgentRequest(transcript: transcript, agent: TranscriptAgentHandoffTests.claude,
                                             instruction: "Summarize", notes: [])
        let files = try AgentHandoffPayload.writeFiles(for: handoff, in: directory.appending(path: "handoff"))
        XCTAssertNil(try Data(contentsOf: files.transcriptURL).range(of: address))
        XCTAssertFalse(AgentHandoffPayload.prompt(for: handoff, files: files).contains(marker))
        return transcript
    }
}

private actor FailFirstTranscription: TranscriptionStageRunning {
    let runner: any TranscriptionStageRunning
    var failed = false

    init(_ runner: any TranscriptionStageRunning) { self.runner = runner }

    func run(stage: TranscriptionJobState, job: TranscriptionJob) async throws -> TranscriptionStageOutput {
        if stage == .transcribing && !failed {
            failed = true
            throw CocoaError(.fileReadUnknown)
        }
        return try await runner.run(stage: stage, job: job)
    }
}
