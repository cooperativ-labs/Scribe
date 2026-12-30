import AVFoundation
import Foundation
import ScribeAppCore
import Speakers
import XCTest
@testable import Transcription

/// The milestone 5 gate: folder → transcript → review → three-format export.
///
/// Every link is the shipping object. The real `FolderImportService` scans real
/// encoded media, the real `TranscriptionCoordinator` snapshots and queues it,
/// the real `TranscriptAssemblyStageRunner` reconciles timings and builds turns,
/// the real `TranscriptStore` reads the run back off disk, and the real
/// `TranscriptViewModel` exports through the real exporters. Only the four
/// stages that load Core ML models are scripted, and they are scripted by
/// writing exactly the artifacts the helper writes.
final class ModuleIntegrationTests: XCTestCase {
    private var root: URL!
    private var storeURL: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Scribe Module Integration \(UUID().uuidString)", isDirectory: true)
        storeURL = root.appending(path: "Meeting Transcripts", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testRecorderHandoffUsesOneMeetingSourceAndDeletesAllManagedAudio() async throws {
        let sessionID = UUID()
        let meeting = storeURL.appending(path: RecorderMeetingDirectory.name(for: sessionID), directoryHint: .isDirectory)
        let capture = meeting.appending(path: RecorderMeetingDirectory.captureDirectoryName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: true)
        let raw = capture.appending(path: "microphone.caf")
        try Data("original capture".utf8).write(to: raw)
        let source = meeting.appending(path: RecorderMeetingDirectory.sourceFileName)
        let audio = Data("verified recorder mix".utf8)
        try audio.write(to: source)
        let manifest = RecorderSessionManifest(
            sessionID: sessionID,
            appBuild: "tests",
            macOSVersion: "tests",
            startedAt: Date(timeIntervalSince1970: 0),
            completionStatus: .complete,
            capture: CaptureMetadata(
                state: .complete,
                scope: CaptureScope(applicationBundleIdentifiers: [], processIdentifiers: []),
                microphone: AudioDeviceIdentity(uniqueID: "mic", name: "Microphone")
            ),
            tracks: RecorderTrackCollection(finalTrack: RecorderTrackManifest(
                sourceFormat: AudioSourceFormat(sampleRate: 48_000, channelCount: 1, formatDescription: "aac-lc"),
                firstMediaTimestampSeconds: 0,
                frameCount: 48_000,
                fileName: source.lastPathComponent,
                checksum: FileContentHash.sha256(of: audio)
            )),
            processing: ProcessingMetadata(state: .complete)
        )
        try RecorderSessionManifestCodec.encode(manifest).write(to: meeting.appending(path: "metadata.json"))
        let coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: storeURL),
            stageRunner: ScriptedWorkerStageRunner(hostStageRunner: TranscriptAssemblyStageRunner())
        )

        let job = try await coordinator.enqueue(TranscriptionRequest(
            sourceURL: source,
            recorderSessionDirectory: meeting,
            modelProfileID: "parakeet-v3",
            provenance: TranscriptionProvenance(producerID: TranscriptionProvenance.recorderProducerID, sessionID: sessionID)
        ))

        XCTAssertEqual(job.sourceSnapshotURL.path, source.path)
        XCTAssertEqual(job.meetingDirectoryURL.path, meeting.path)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: storeURL.path).filter { !$0.hasPrefix(".") }, [meeting.lastPathComponent])

        await coordinator.runPending()
        let rerun = try await coordinator.retranscribe(job, modelProfileID: "parakeet-v3", speakerCount: .automatic)
        XCTAssertEqual(rerun.sourceSnapshotURL.path, source.path)
        XCTAssertEqual(rerun.meetingDirectoryURL.path, meeting.path)
        await coordinator.runPending()

        let store = TranscriptStore(storeDirectoryURL: storeURL)
        try store.deleteAudio(containingRunID: rerun.runID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: capture.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.runDirectoryURL.appending(path: "prepared.wav").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rerun.runDirectoryURL.appending(path: "prepared.wav").path))
        XCTAssertNotNil(store.run(withRunID: rerun.runID)?.transcript)
    }

    func testAChosenFolderReachesEveryExportFormatThroughReview() async throws {
        let ffprobe = try findExecutable(named: "ffprobe")
        let folder = root.appending(path: "Recordings", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let meeting = try writeAudio(named: "team sync.wav", in: folder, seconds: 6)
        // A file the prober refuses. One bad file in a folder must not stop the
        // rest of the folder from being transcribed.
        try Data([0x00, 0xF1, 0xB5, 0x7E]).write(to: folder.appending(path: "broken.flac"))

        let result = try FolderImportService(prober: MediaProber(ffprobeURL: ffprobe)).scan(
            folder,
            options: FolderImportOptions(
                configuration: ImportConfiguration(modelProfileID: "parakeet-v3"),
                transcriptStoreDirectory: storeURL
            )
        )
        XCTAssertEqual(result.preselectedFiles.map(\.relativePath), ["team sync.wav"])
        XCTAssertEqual(result.failedFiles.map(\.relativePath), ["broken.flac"])

        let coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: storeURL),
            stageRunner: ScriptedWorkerStageRunner(hostStageRunner: TranscriptAssemblyStageRunner())
        )
        for file in result.preselectedFiles {
            _ = try await coordinator.enqueue(TranscriptionRequest(sourceURL: file.url, modelProfileID: "parakeet-v3"))
        }
        await coordinator.runPending()

        // Review reads the store, not the coordinator: a completed job is
        // forgotten in memory and must still be reviewable after a relaunch.
        let store = TranscriptStore(storeDirectoryURL: storeURL)
        let runs = store.latestRunPerSource()
        XCTAssertEqual(runs.count, 1)
        let run = try XCTUnwrap(runs.first)
        XCTAssertEqual(run.job.state, .complete)
        XCTAssertEqual(run.transcript?.source.filename, "team sync.wav")
        // The snapshot the transcript points at is a copy the module owns; the
        // original the user chose is untouched.
        XCTAssertTrue(FileManager.default.fileExists(atPath: run.job.sourceSnapshotURL.path))
        XCTAssertNotEqual(run.job.sourceSnapshotURL.standardizedFileURL, meeting.standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: meeting.path))

        let transcript = try XCTUnwrap(run.transcript)
        XCTAssertEqual(transcript.segments.map(\.text), ["Hello there.", "Good to see you.", "Shall we start?"])
        XCTAssertEqual(transcript.segments.map(\.speakerLabel), ["Speaker 1", "Speaker 2", "Speaker 1"])
        // A → B → A stays in chronological order through the whole pipeline.
        XCTAssertEqual(transcript.segments.map(\.startMs).sorted(), transcript.segments.map(\.startMs))
        XCTAssertNoThrow(try CanonicalTranscriptValidator.validate(transcript))
        guard case let .object(grouping)? = transcript.processingOptions["display_grouping"] else {
            return XCTFail("Missing display grouping provenance")
        }
        XCTAssertEqual(grouping["pause_split_ms"], .number(1_000))
        XCTAssertEqual(grouping["preferred_duration_ms"], .number(12_000))
        XCTAssertEqual(grouping["preferred_word_count"], .number(40))
        XCTAssertEqual(grouping["maximum_duration_ms"], .number(30_000))
        XCTAssertEqual(grouping["maximum_word_count"], .number(80))

        let playback = RecordingPlayback()
        let model = await TranscriptViewModel(
            files: store.latestRunPerSource().map(TranscriptReviewFile.init),
            playback: playback,
            revisionStore: TranscriptStoreRevisionWriter(store: store)
        )
        let exports = root.appending(path: "Exports", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        await MainActor.run { model.export(Set(TranscriptExportFormat.allCases), to: exports) }

        let outcomes = await model.exportOutcomes
        XCTAssertEqual(outcomes.count, TranscriptExportFormat.allCases.count)
        for outcome in outcomes {
            XCTAssertTrue(outcome.succeeded, "\(outcome.format) failed: \(outcome.errorMessage ?? "")")
            let url = try XCTUnwrap(outcome.destinationURL)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
        let text = try String(contentsOf: exports.appending(path: "team sync.txt"), encoding: .utf8)
        XCTAssertTrue(text.contains("Speaker 1: Hello there."), "TXT export was:\n\(text)")
        let srt = try String(contentsOf: exports.appending(path: "team sync.srt"), encoding: .utf8)
        XCTAssertTrue(srt.contains("-->"), "SRT export was:\n\(srt)")
        let json = try CanonicalTranscriptCodec.decode(Data(contentsOf: exports.appending(path: "team sync.json")))
        XCTAssertEqual(json.segments.count, transcript.segments.count)
        let knowledgebase = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: exports.appending(path: "team sync.kb.json"))) as? [String: Any]
        )
        XCTAssertEqual(knowledgebase["schema"] as? String, KnowledgebaseTranscriptExporter.schema)
        XCTAssertEqual((knowledgebase["segments"] as? [Any])?.count, transcript.segments.count)
    }

    func testCollapsedAutomaticDiarizationIsReviewableAndKeepsEngineEvidence() async throws {
        let source = try writeAudio(named: "imbalanced call.wav", in: root, seconds: 6)
        let coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: storeURL),
            stageRunner: ScriptedWorkerStageRunner(
                hostStageRunner: TranscriptAssemblyStageRunner(),
                collapsedDiagnostics: true
            )
        )
        _ = try await coordinator.enqueue(TranscriptionRequest(sourceURL: source, modelProfileID: "parakeet-v3"))
        await coordinator.runPending()

        let transcript = try XCTUnwrap(TranscriptStore(storeDirectoryURL: storeURL).latestRunPerSource().first?.transcript)
        XCTAssertEqual(transcript.status, .completeWithWarnings)
        XCTAssertTrue(transcript.warnings.contains { $0.code == "transcription.diarization.collapsedOccupancy" })
        XCTAssertEqual(
            transcript.engineRevisions["diarization_runtime"],
            "FluidAudio 0.15.6@4dbf4f9f9a5ff3a53ade848d7ba4e3df13db859b"
        )
        XCTAssertEqual(transcript.engineRevisions["diarization_models"], "model-revision")
        XCTAssertEqual(transcript.processingOptions["speaker_count"], .string("automatic"))
        XCTAssertEqual(
            transcript.processingOptions["speaker_attribution"],
            .object([
                "provenance": .string("speaker-turn-attribution-v3"),
                "phrase": .object([
                    "mode": .string("same_asr_span_pause_bounded_overlap_sum"),
                    "override_minimum_lead_ratio": .number(0.2),
                ]),
                "nearest_interval": .object([
                    "maximum_distance_ms": .number(250),
                    "segment_distance_aggregation": .string("maximum_word_distance"),
                    "attribution_source": .string("inferred"),
                    "rejects_competing_intervals": .boolean(true),
                ]),
                "confidence": .object([
                    "provenance": .string("word-overlap-margin-v1"),
                    "formula": .string("(strongest_overlap_ms-runner_up_overlap_ms)/word_duration_ms"),
                    "segment_aggregation": .string("minimum_word_confidence"),
                ]),
                "timeline": .object([
                    "provenance": .string("interval-extension-quality-v1"),
                    "mode": .string("exclusive_for_attribution_only"),
                    "preserves_canonical_intervals": .boolean(true),
                ]),
            ])
        )
        guard case let .object(diagnostics)? = transcript.processingOptions["diarization_diagnostics"] else {
            return XCTFail("Missing diarization diagnostics")
        }
        XCTAssertEqual(diagnostics["separation_appears_collapsed"], .boolean(true))
    }

    func testCompletedRunUsesParticipantHintsAndKeepsUnlistedVoicesEligible() async throws {
        let speakerStore = try SpeakerProfileStore(directoryURL: root.appending(path: "Speakers"))
        _ = try await speakerStore.setCurrentEmbeddingModel(SpeakerPinnedEmbeddingFormat.model)
        func enroll(_ name: String, vector: [Float]) async throws -> UUID {
            let profile = try await speakerStore.createProfile(SpeakerProfileDraft(displayName: name))
            _ = try await speakerStore.addSignature(
                profileID: profile.profileID,
                draft: SpeakerSignatureDraft(
                    embeddingVector: vector,
                    embeddingModel: SpeakerPinnedEmbeddingFormat.model,
                    preprocessingVersion: SpeakerPinnedEmbeddingFormat.preprocessingVersion,
                    normalizationVersion: SpeakerPinnedEmbeddingFormat.normalizationVersion,
                    transformVersion: SpeakerPinnedEmbeddingFormat.transformVersion,
                    usableSpeechDuration: 20,
                    enrollmentSourceID: "earlier-recording",
                    selectedTimeRanges: [SpeakerTimeRange(startMs: 0, endMs: 20_000)]
                )
            )
            return profile.profileID
        }
        let alice = try await enroll("Alice", vector: [0.94, 0.3411744, 0, 0])
        _ = try await enroll("Close voice", vector: [0.90, 0.4358899, 0, 0])
        let unlisted = try await enroll("Unlisted", vector: [0, 0, 1, 0])
        let silent = try await enroll("Silent", vector: [0, 0, 0, 1])
        let format = SpeakerPinnedEmbeddingFormat.self
        let embeddings = [
            WorkerSpeakerEmbeddingRecord(
                speakerID: "speaker_1", vector: [1, 0, 0, 0],
                modelID: format.modelID, modelRevision: format.modelRevision,
                preprocessingVersion: format.preprocessingVersion,
                normalizationVersion: format.normalizationVersion
            ),
            WorkerSpeakerEmbeddingRecord(
                speakerID: "speaker_2", vector: [0, 0, 1, 0],
                modelID: format.modelID, modelRevision: format.modelRevision,
                preprocessingVersion: format.preprocessingVersion,
                normalizationVersion: format.normalizationVersion
            ),
        ]
        let assembly = TranscriptAssemblyStageRunner(speakerLibrary: speakerStore)
        let coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: storeURL),
            stageRunner: ScriptedWorkerStageRunner(hostStageRunner: assembly, embeddings: embeddings)
        )

        let cases: [[UUID]?] = [nil, [], [alice, silent]]
        let store = TranscriptStore(storeDirectoryURL: storeURL)
        var baselineSegments: [TranscriptSegment] = []
        for (index, participants) in cases.enumerated() {
            let source = try writeAudio(named: "known voice \(index).wav", in: root, seconds: 6)
            let job = try await coordinator.enqueue(TranscriptionRequest(
                sourceURL: source, modelProfileID: "parakeet-v3", participantProfileIDs: participants
            ))
            await coordinator.runPending()

            let run = try XCTUnwrap(store.run(withRunID: job.runID))
            let transcript = try XCTUnwrap(run.transcript)
            let namedAlice = participants?.contains(alice) == true
            let aliceLabel = namedAlice ? "Alice" : "Speaker 1"
            XCTAssertEqual(transcript.speakers[0].labelSnapshot, aliceLabel)
            XCTAssertEqual(transcript.speakers[0].identityAssignment, namedAlice ? .automatic : .unmatched)
            XCTAssertEqual(transcript.speakers[0].profileID, namedAlice ? alice.uuidString : nil)
            XCTAssertEqual(transcript.segments.first?.speakerLabel, aliceLabel)
            XCTAssertEqual(transcript.speakers[1].profileID, unlisted.uuidString)
            XCTAssertEqual(transcript.speakers[1].identityAssignment, .automatic)
            XCTAssertFalse(transcript.speakers.contains { $0.profileID == silent.uuidString })

            let reviewFile = TranscriptReviewFile(run)
            let evidence = try XCTUnwrap(reviewFile.suggestions.first { $0.speakerID == "speaker_1" })
            XCTAssertEqual(evidence.person.profileID, alice)
            XCTAssertEqual(evidence.score, 0.94, accuracy: 0.001)
            XCTAssertEqual(evidence.appliedAutomatically, namedAlice)
            let model = await TranscriptViewModel(files: [reviewFile], playback: RecordingPlayback())
            let rows = await model.speakerRows
            XCTAssertEqual(rows.first { $0.speakerID == "speaker_1" }?.suggestion, evidence)

            if index == 0 { baselineSegments = transcript.segments }
            XCTAssertEqual(transcript.segments.map(\.speakerID), baselineSegments.map(\.speakerID))
            XCTAssertEqual(transcript.segments.map(\.startMs), baselineSegments.map(\.startMs))
            XCTAssertEqual(transcript.segments.map(\.endMs), baselineSegments.map(\.endMs))
        }
    }

    /// Selecting a segment seeks the retained snapshot, which is what makes a
    /// speaker label checkable rather than merely displayed.
    func testSelectingASegmentSeeksTheStoredSnapshot() async throws {
        let source = try writeAudio(named: "call.wav", in: root, seconds: 4)
        let coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: storeURL, removePreparedAudioOnCompletion: true),
            stageRunner: ScriptedWorkerStageRunner(hostStageRunner: TranscriptAssemblyStageRunner())
        )
        let job = try await coordinator.enqueue(TranscriptionRequest(sourceURL: source, modelProfileID: "parakeet-v3"))
        await coordinator.runPending()

        let store = TranscriptStore(storeDirectoryURL: storeURL)
        let run = try XCTUnwrap(store.run(withRunID: job.runID))
        XCTAssertEqual(run.job.state, .complete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.runDirectoryURL.appending(path: "prepared.wav").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: run.runDirectoryURL.appending(path: TranscriptRunArtifact.prepare).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: run.job.sourceSnapshotURL.path))
        let playback = RecordingPlayback()
        let model = await TranscriptViewModel(
            files: store.latestRunPerSource().map(TranscriptReviewFile.init),
            playback: playback
        )
        let segment = try await MainActor.run { try XCTUnwrap(model.chronologicalSegments.dropFirst().first) }
        await MainActor.run { model.select(segment: segment) }

        let loaded = await playback.loadedURL
        let seeks = await playback.seeks
        XCTAssertEqual(loaded?.standardizedFileURL, store.latestRunPerSource().first?.job.sourceSnapshotURL.standardizedFileURL)
        XCTAssertEqual(seeks, [segment.startMs])
    }

    func testFailedCompletionWriteKeepsPreparedAudio() async throws {
        let source = try writeAudio(named: "call.wav", in: root, seconds: 4)
        let writer = AtomicReplaceFileWriter { temporary, destination in
            let data = try Data(contentsOf: temporary)
            if destination.lastPathComponent == "job.json",
               (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["state"] as? String == "complete" {
                throw CocoaError(.fileWriteNoPermission)
            }
            try data.write(to: destination, options: .atomic)
            try FileManager.default.removeItem(at: temporary)
        }
        let coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: storeURL, removePreparedAudioOnCompletion: true),
            stageRunner: ScriptedWorkerStageRunner(hostStageRunner: TranscriptAssemblyStageRunner()),
            writer: writer
        )
        let job = try await coordinator.enqueue(.init(sourceURL: source, modelProfileID: "parakeet-v3"))

        await coordinator.runPending()

        let store = TranscriptStore(storeDirectoryURL: storeURL)
        let run = try XCTUnwrap(store.run(withRunID: job.runID))
        XCTAssertNotEqual(run.job.state, .complete)
        XCTAssertNotNil(run.transcript)
        XCTAssertTrue(FileManager.default.fileExists(atPath: run.runDirectoryURL.appending(path: "prepared.wav").path))
    }

    func testMismatchedSourceSnapshotKeepsPreparedAudio() async throws {
        let source = try writeAudio(named: "call.wav", in: root, seconds: 4)
        let coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: storeURL, removePreparedAudioOnCompletion: true),
            stageRunner: ScriptedWorkerStageRunner(hostStageRunner: TranscriptAssemblyStageRunner())
        )
        let job = try await coordinator.enqueue(.init(sourceURL: source, modelProfileID: "parakeet-v3"))
        try Data("changed source".utf8).write(to: job.sourceSnapshotURL, options: .atomic)

        await coordinator.runPending()

        let store = TranscriptStore(storeDirectoryURL: storeURL)
        let run = try XCTUnwrap(store.run(withRunID: job.runID))
        XCTAssertEqual(run.job.state, .complete)
        XCTAssertNotNil(run.transcript)
        XCTAssertTrue(FileManager.default.fileExists(atPath: run.runDirectoryURL.appending(path: "prepared.wav").path))
    }

    /// Deleting from review removes the whole meeting from the store: the
    /// snapshot and its runs, so nothing older resurfaces in the list.
    func testDeletingAReviewedFileRemovesItsMeetingFromTheStore() async throws {
        let source = try writeAudio(named: "call.wav", in: root, seconds: 4)
        let coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: storeURL),
            stageRunner: ScriptedWorkerStageRunner(hostStageRunner: TranscriptAssemblyStageRunner())
        )
        _ = try await coordinator.enqueue(TranscriptionRequest(sourceURL: source, modelProfileID: "parakeet-v3"))
        await coordinator.runPending()

        let store = TranscriptStore(storeDirectoryURL: storeURL)
        let run = try XCTUnwrap(store.latestRunPerSource().first)
        let meeting = run.runDirectoryURL.deletingLastPathComponent().deletingLastPathComponent()
        XCTAssertTrue(FileManager.default.fileExists(atPath: meeting.path))

        let model = await TranscriptViewModel(
            files: store.latestRunPerSource().map(TranscriptReviewFile.init),
            playback: RecordingPlayback(),
            fileDeleter: TranscriptStoreFileDeleter(store: store)
        )
        await MainActor.run { model.delete(fileID: run.job.runID.uuidString) }

        let remaining = await MainActor.run { model.files }
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: meeting.path))
        XCTAssertTrue(store.runs().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "the original the user chose is untouched")
    }

    /// Deleting only the audio removes the snapshot and the prepared audio,
    /// keeps every transcript artifact, and the run still lists without audio.
    func testDeletingAudioKeepsTheTranscriptInTheStore() async throws {
        let source = try writeAudio(named: "call.wav", in: root, seconds: 4)
        let coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: storeURL),
            stageRunner: ScriptedWorkerStageRunner(hostStageRunner: TranscriptAssemblyStageRunner())
        )
        _ = try await coordinator.enqueue(TranscriptionRequest(sourceURL: source, modelProfileID: "parakeet-v3"))
        await coordinator.runPending()

        let store = TranscriptStore(storeDirectoryURL: storeURL)
        let run = try XCTUnwrap(store.latestRunPerSource().first)
        let prepared = run.runDirectoryURL.appending(path: "prepared.wav")
        XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.path))
        XCTAssertTrue(TranscriptReviewFile(run).hasAudio)

        try TranscriptStoreFileDeleter(store: store).deleteAudio(fileID: run.job.runID.uuidString)

        XCTAssertFalse(FileManager.default.fileExists(atPath: run.job.sourceSnapshotURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: run.runDirectoryURL.appending(path: TranscriptRunArtifact.canonicalTranscript).path))
        let reloaded = try XCTUnwrap(store.latestRunPerSource().first)
        XCTAssertEqual(reloaded.transcript, run.transcript)
        XCTAssertFalse(TranscriptReviewFile(reloaded).hasAudio)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "the original the user chose is untouched")
    }

    /// Combining two finished recordings joins their audio and transcripts into
    /// one new meeting, removes both originals, and leaves a run a later
    /// retranscription recognises as the same recording.
    func testCombiningTwoRecordingsJoinsAudioAndTranscriptsIntoOneMeeting() async throws {
        let firstSource = try writeAudio(named: "call part 1.wav", in: root, seconds: 4)
        let secondSource = try writeAudio(named: "call part 2.wav", in: root, seconds: 3)
        let coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: storeURL),
            stageRunner: ScriptedWorkerStageRunner(hostStageRunner: TranscriptAssemblyStageRunner())
        )
        _ = try await coordinator.enqueue(TranscriptionRequest(
            sourceURL: firstSource, speakerCount: .upTo(3), modelProfileID: "parakeet-v3", speakerCountSource: .recording
        ))
        _ = try await coordinator.enqueue(TranscriptionRequest(sourceURL: secondSource, modelProfileID: "parakeet-v3"))
        await coordinator.runPending()

        let store = TranscriptStore(storeDirectoryURL: storeURL)
        let runs = store.latestRunPerSource()
        XCTAssertEqual(runs.count, 2)
        let first = try XCTUnwrap(runs.first { $0.job.request.sourceURL.lastPathComponent == "call part 1.wav" })
        let second = try XCTUnwrap(runs.first { $0.job.request.sourceURL.lastPathComponent == "call part 2.wav" })
        let firstTranscript = try XCTUnwrap(first.transcript)
        let secondTranscript = try XCTUnwrap(second.transcript)

        let combinedFile = try await TranscriptStoreRecordingCombiner(store: store)
            .combine(firstFileID: first.job.runID.uuidString, secondFileID: second.job.runID.uuidString)

        let remaining = store.latestRunPerSource()
        XCTAssertEqual(remaining.count, 1, "both originals are replaced by the combined meeting")
        let combined = try XCTUnwrap(remaining.first)
        XCTAssertEqual(combined.job.runID.uuidString, combinedFile.id)
        XCTAssertEqual(combined.job.state, .complete)
        XCTAssertTrue(combinedFile.hasAudio)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.job.sourceSnapshotURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.job.sourceSnapshotURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstSource.path), "the originals the user chose are untouched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondSource.path))

        let transcript = try XCTUnwrap(combined.transcript)
        XCTAssertNoThrow(try CanonicalTranscriptValidator.validate(transcript))
        XCTAssertEqual(transcript.transcriptID, firstTranscript.transcriptID)
        XCTAssertEqual(transcript.segments.count, firstTranscript.segments.count + secondTranscript.segments.count)
        XCTAssertEqual(Double(transcript.source.durationMs), 7_000, accuracy: 100)
        let audio = try await AVURLAsset(url: combined.job.sourceSnapshotURL).load(.duration)
        XCTAssertEqual(audio.seconds, 7, accuracy: 0.1)
        let secondStart = try XCTUnwrap(secondTranscript.segments.first?.startMs)
        let shifted = transcript.segments[firstTranscript.segments.count]
        XCTAssertEqual(Double(shifted.startMs - secondStart), 4_000, accuracy: 100)

        // A rerun of the combined recording stays in its meeting rather than
        // starting a separate one.
        let rerun = try await coordinator.retranscribe(combined.job, modelProfileID: "parakeet-v3", speakerCount: .automatic)
        XCTAssertNil(combined.job.request.speakerCountSource, "one meeting's maximum does not describe both")
        XCTAssertEqual(rerun.request.speakerCount, .automatic)
        XCTAssertEqual(
            rerun.runDirectoryURL.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL,
            combined.runDirectoryURL.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
        )
    }

    /// Without its audio a recording cannot be combined, and nothing is touched.
    func testCombiningRefusesARecordingWhoseAudioWasDeleted() async throws {
        let firstSource = try writeAudio(named: "a.wav", in: root, seconds: 2)
        let secondSource = try writeAudio(named: "b.wav", in: root, seconds: 3)
        let coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: storeURL),
            stageRunner: ScriptedWorkerStageRunner(hostStageRunner: TranscriptAssemblyStageRunner())
        )
        _ = try await coordinator.enqueue(TranscriptionRequest(sourceURL: firstSource, modelProfileID: "parakeet-v3"))
        _ = try await coordinator.enqueue(TranscriptionRequest(sourceURL: secondSource, modelProfileID: "parakeet-v3"))
        await coordinator.runPending()
        let store = TranscriptStore(storeDirectoryURL: storeURL)
        let runs = store.latestRunPerSource()
        try store.deleteAudio(containingRunID: runs[1].job.runID)

        do {
            try await store.combineRecordings(firstRunID: runs[0].job.runID, secondRunID: runs[1].job.runID)
            XCTFail("combining without audio should fail")
        } catch {
            XCTAssertEqual(error as? TranscriptStoreError, .audioDeleted)
        }
        XCTAssertEqual(store.latestRunPerSource().count, 2)
    }

    /// A run that fails mid-pipeline keeps its earlier checkpoints and is
    /// presented as failed rather than as an empty transcript.
    func testAFailedAssemblyIsReportedWithoutInventingATranscript() async throws {
        let source = try writeAudio(named: "call.wav", in: root, seconds: 4)
        let coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: storeURL),
            // Diarization commits nothing, so assembly cannot read its artifact.
            stageRunner: ScriptedWorkerStageRunner(hostStageRunner: TranscriptAssemblyStageRunner(), writesDiarization: false)
        )
        _ = try await coordinator.enqueue(TranscriptionRequest(sourceURL: source, modelProfileID: "parakeet-v3"))
        await coordinator.runPending()

        let store = TranscriptStore(storeDirectoryURL: storeURL)
        let run = try XCTUnwrap(store.latestRunPerSource().first)
        XCTAssertEqual(run.job.state, .failed)
        XCTAssertNil(run.transcript)
        XCTAssertNotNil(run.job.checkpoints[.transcribing], "the completed stages before the failure must survive it")
        XCTAssertEqual(TranscriptReviewFile(run).jobState, .failed(message: "This transcription failed."))
        XCTAssertNotNil(TranscriptReviewFile(run).processingError)
    }

    func testVocabularySpansReachCanonicalReviewAndEveryExport() async throws {
        let source = try writeAudio(named: "vocabulary.wav", in: root, seconds: 6)
        let replacement = WorkerVocabularyReplacement(original: "Hello there.", replacement: "Clear Comply", startSeconds: 0.1, endSeconds: 1.2)
        let runner = ScriptedWorkerStageRunner(hostStageRunner: TranscriptAssemblyStageRunner(), vocabularyReplacements: [replacement])
        let coordinator = try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: storeURL), stageRunner: runner)
        _ = try await coordinator.enqueue(.init(sourceURL: source, modelProfileID: "parakeet-v3"))
        await coordinator.runPending()
        let store = TranscriptStore(storeDirectoryURL: storeURL)
        let run = try XCTUnwrap(store.latestRunPerSource().first)
        let transcript = try XCTUnwrap(run.transcript)
        XCTAssertEqual(transcript.segments.first?.text, "Clear Comply.")
        XCTAssertNoThrow(try CanonicalTranscriptValidator.validate(transcript))
        let words = try JSONDecoder().decode(ReconciledWordsRecord.self, from: Data(contentsOf: run.job.runDirectoryURL.appendingPathComponent("words.json")))
        XCTAssertEqual(words.words.first?.text, "Clear Comply.")
        XCTAssertEqual(words.words.first?.startMs, 100)
        XCTAssertEqual(words.words.first?.endMs, 1200)
        let raw = try WorkerASRTranscriptCodec.decode(Data(contentsOf: run.job.runDirectoryURL.appendingPathComponent("transcript.json")))
        XCTAssertTrue(raw.tokens.first?.text.contains("Hello") == true)
        let model = await TranscriptViewModel(files: store.latestRunPerSource().map(TranscriptReviewFile.init), playback: RecordingPlayback())
        let exports = root.appendingPathComponent("vocabulary-exports")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        await MainActor.run { model.export(Set(TranscriptExportFormat.allCases), to: exports) }
        for suffix in ["txt", "srt", "json", "kb.json"] {
            let text = try String(contentsOf: exports.appendingPathComponent("vocabulary.\(suffix)"), encoding: .utf8)
            XCTAssertTrue(text.contains("Clear Comply"), "\(suffix) omitted canonical correction")
        }
    }

    func testMissingVocabularyAssetsRemainReviewableWithWarning() async throws {
        let source = try writeAudio(named: "missing-vocabulary.wav", in: root, seconds: 6)
        let coordinator = try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: storeURL), stageRunner: ScriptedWorkerStageRunner(hostStageRunner: TranscriptAssemblyStageRunner(), vocabularyWarning: "vocabulary_assets_unavailable"))
        _ = try await coordinator.enqueue(.init(sourceURL: source, modelProfileID: "parakeet-v3"))
        await coordinator.runPending()
        let transcript = try XCTUnwrap(TranscriptStore(storeDirectoryURL: storeURL).latestRunPerSource().first?.transcript)
        XCTAssertEqual(transcript.segments.first?.text, "Hello there.")
        XCTAssertTrue(transcript.warnings.contains { $0.code == "vocabulary_assets_unavailable" })
    }

    // MARK: - Helpers

    @discardableResult
    private func writeAudio(named name: String, in directory: URL, seconds: Double) throws -> URL {
        let url = directory.appending(path: name)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let frames = AVAudioFrameCount(48_000 * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for frame in 0..<Int(frames) { buffer.floatChannelData![0][frame] = sin(Float(frame) * 0.02) * 0.4 }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }

    private func findExecutable(named name: String) throws -> URL {
        let environmentName = "SCRIBE_\(name.uppercased())"
        if let path = ProcessInfo.processInfo.environment[environmentName], FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        for path in ["/usr/local/bin/\(name)", "/opt/homebrew/bin/\(name)"] where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        throw XCTSkip("Install the pinned FFmpeg toolchain with Scripts/build-ffmpeg.sh, then set \(environmentName) for this integration test.")
    }
}

/// Writes the artifacts the bundled helper writes, without loading a model.
///
/// The point of the seam is that the coordinator and the host stages only ever
/// see committed files. Producing those files directly exercises the same
/// contract the real helper satisfies, which `WorkerIntegrationTests` covers
/// separately against the real binary.
struct ScriptedWorkerStageRunner: TranscriptionStageRunning {
    let hostStageRunner: any TranscriptionStageRunning
    var writesDiarization = true
    var embeddings: [WorkerSpeakerEmbeddingRecord] = []
    var collapsedDiagnostics = false
    var vocabularyReplacements: [WorkerVocabularyReplacement] = []
    var vocabularyWarning: String?

    func run(stage: TranscriptionJobState, job: TranscriptionJob) async throws -> TranscriptionStageOutput {
        switch stage {
        case .preparing:
            let prepared = job.runDirectoryURL.appending(path: "prepared.wav")
            try AtomicReplaceFileWriter().write(Data("RIFF".utf8), to: prepared)
            return TranscriptionStageOutput(artifactURL: try write([
                "preparedAudioPath": .string(prepared.path),
                "sourceDurationSeconds": .number(6),
                "sampleRate": .number(16_000),
                "channels": .number(1),
            ], named: TranscriptRunArtifact.prepare, in: job))
        case .transcribing:
            var transcript = WorkerASRTranscript(
                text: "Hello there. Good to see you. Shall we start?",
                tokens: Self.tokens,
                sourceDurationSeconds: 6
            )
            transcript.vocabularyReplacements = vocabularyReplacements
            transcript.vocabularyWarning = vocabularyWarning
            let url = job.runDirectoryURL.appending(path: TranscriptRunArtifact.workerTranscript)
            try AtomicReplaceFileWriter().write(try WorkerASRTranscriptCodec.encode(transcript), to: url)
            return TranscriptionStageOutput(artifactURL: url)
        case .diarizing:
            guard writesDiarization else { return TranscriptionStageOutput() }
            var artifact: [String: JSONValue] = [
                "sourceDurationSeconds": .number(6),
                "usedDiskBackedAudio": .boolean(false),
                "intervals": .array([
                    interval(speaker: "speaker_1", start: 0, end: 1.6),
                    interval(speaker: "speaker_2", start: 1.7, end: 3.4),
                    interval(speaker: "speaker_1", start: 3.5, end: 5.4),
                ]),
            ]
            if collapsedDiagnostics {
                artifact["engine"] = .object([
                    "runtime": .string("FluidAudio 0.15.6"),
                    "runtimeRevision": .string("4dbf4f9f9a5ff3a53ade848d7ba4e3df13db859b"),
                    "modelRevision": .string("model-revision"),
                ])
                artifact["configuration"] = .object([
                    "knownSpeakerCount": .null,
                    "clusteringThreshold": .number(0.6),
                    "embeddingExcludeOverlap": .boolean(true),
                    "minimumEmbeddingDurationSeconds": .number(1),
                    "segmentationStepRatio": .number(0.2),
                    "preserveOverlappingIntervals": .boolean(true),
                    "constrainedAssignment": .boolean(true),
                    "warmStartFa": .number(0.07),
                    "warmStartFb": .number(0.8),
                    "maximumVBxIterations": .number(20),
                ])
                artifact["clusteringDiagnostics"] = .object([
                    "heuristicVersion": .string("dominant-occupancy-v1"),
                    "embeddingCount": .number(100),
                    "intervalCount": .number(3),
                    "overlapIntervalCount": .number(0),
                    "occupancies": .array([]),
                    "dominantEmbeddingFraction": .number(0.96),
                    "dominantIntervalFraction": .number(0.99),
                    "separationAppearsCollapsed": .boolean(true),
                ])
            }
            return TranscriptionStageOutput(artifactURL: try write(
                artifact,
                named: TranscriptRunArtifact.diarization,
                in: job
            ))
        case .matchingSpeakers:
            let url = job.runDirectoryURL.appending(path: TranscriptRunArtifact.embeddings)
            try AtomicReplaceFileWriter().write(try JSONEncoder().encode(embeddings), to: url)
            return try await hostStageRunner.run(stage: stage, job: job)
        default:
            return try await hostStageRunner.run(stage: stage, job: job)
        }
    }

    /// Three turns of two speakers, A → B → A, with word timings inside them.
    private static let tokens: [WorkerTimedToken] = {
        let script: [(String, Double, Double)] = [
            ("Hello", 0.10, 0.55), (" there.", 0.60, 1.20),
            (" Good", 1.80, 2.10), (" to", 2.15, 2.35), (" see", 2.40, 2.70), (" you.", 2.75, 3.20),
            (" Shall", 3.60, 3.95), (" we", 4.00, 4.20), (" start?", 4.25, 5.00),
        ]
        return script.enumerated().map { index, token in
            WorkerTimedToken(text: token.0, tokenID: index + 1, startSeconds: token.1, endSeconds: token.2)
        }
    }()

    private func interval(speaker: String, start: Double, end: Double) -> JSONValue {
        .object([
            "speakerID": .string(speaker),
            "startSeconds": .number(start),
            "endSeconds": .number(end),
            "qualityScore": .number(0.9),
            "overlapsAnotherSpeaker": .boolean(false),
        ])
    }

    private func write(_ value: [String: JSONValue], named name: String, in job: TranscriptionJob) throws -> URL {
        let url = job.runDirectoryURL.appending(path: name)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try AtomicReplaceFileWriter().write(try encoder.encode(value), to: url)
        return url
    }
}

/// Records what review asked playback to do.
@MainActor
final class RecordingPlayback: TranscriptPlaybackSeeking {
    private(set) var loadedURL: URL?
    private(set) var seeks: [Int] = []

    func load(sourceSnapshotURL: URL) { loadedURL = sourceSnapshotURL }
    func seek(toMilliseconds milliseconds: Int) { seeks.append(milliseconds) }
}
