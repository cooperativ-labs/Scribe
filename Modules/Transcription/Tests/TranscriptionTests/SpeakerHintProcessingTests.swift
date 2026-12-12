import Foundation
import ScribeAppCore
import Speakers
import XCTest
@testable import Transcription

/// What a recording's maximum and participants may and may not do once its
/// audio has been separated into voices.
final class SpeakerHintProcessingTests: XCTestCase {
    private var root: URL!
    private var library: SpeakerProfileStore!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Scribe Speaker Hints \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        library = try SpeakerProfileStore(directoryURL: root.appendingPathComponent("library"))
        _ = try await library.setCurrentEmbeddingModel(SpeakerPinnedEmbeddingFormat.model)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    func testOnlyAMatchingVoiceNamesAnExpectedPerson() async throws {
        let ana = try await enroll("Ana", [1, 0, 0, 0])
        let sam = try await enroll("Sam", [0, 1, 0, 0])
        let noVoice = try await library.createProfile(.init(displayName: "No voice")).id
        let former = try await enroll("Former", [0, 0, 1, 0])
        try await library.deleteProfile(profileID: former)

        // Ana speaks. The guest is closest to Sam, who was invited but silent.
        let guest: [Float] = [0, 0.8, 0, 0.6]
        let transcript = try await process(
            voices: ["speaker_1": [1, 0, 0, 0], "speaker_2": guest, "speaker_3": [0, 0, 1, 0]],
            count: .upTo(6),
            participants: [ana, sam, noVoice, former]
        )

        XCTAssertEqual(transcript.speakers.map(\.profileID), [ana.uuidString, nil, nil])
        XCTAssertEqual(transcript.speakers.map(\.labelSnapshot), ["Ana", "Speaker 2", "Speaker 3"])
        XCTAssertEqual(transcript.processingOptions["speaker_count"], .object(["up_to": .number(6)]))

        let recognition = try JSONDecoder().decode(
            SpeakerRecognitionRecord.self,
            from: Data(contentsOf: root.appendingPathComponent(TranscriptRunArtifact.speakerRecognition))
        )
        let suggestion = try XCTUnwrap(recognition.suggestions.first { $0.speakerID == "speaker_2" })
        XCTAssertEqual(suggestion.person.profileID, sam, "a weak match is offered for review")
        XCTAssertNotEqual(suggestion.appliedAutomatically, true)
    }

    func testASilentRecordingHasNoSpeakersWhateverWasExpected() async throws {
        let ana = try await enroll("Ana", [1, 0, 0, 0])
        let transcript = try await process(voices: [:], count: .upTo(3), participants: [ana])
        XCTAssertEqual(transcript.status, .noSpeech)
        XCTAssertEqual(transcript.speakers, [])
        XCTAssertEqual(transcript.segments, [])
    }

    /// A maximum of one puts the recorder and the remote person in one voice.
    /// The microphone then agrees with half of it, which names nobody.
    func testTheMicrophoneDoesNotNameAVoiceALowMaximumMerged() async throws {
        let owner = try await library.createProfile(.init(displayName: "Owner")).id
        try await library.setOwner(profileID: owner)
        try SourceEnergyCheckpoint.write(.init(windows: (0..<200).map { index in
            .init(startMs: index * 100, endMs: (index + 1) * 100,
                  microphonePower: index < 100 ? 0.01 : 0.000001, systemPower: index < 100 ? 0.000001 : 0.01)
        }), in: root)
        func ownersVoices(_ voices: [String: [Float]], turns: [String], count: TranscriptionSpeakerCount) async throws -> [String?] {
            try await process(voices: voices, turns: turns, count: count, participants: [owner], microphone: true)
                .speakers.map(\.profileID)
        }

        let separate = try await ownersVoices(["speaker_1": [1, 0, 0, 0], "speaker_2": [0, 1, 0, 0]],
                                              turns: ["speaker_1", "speaker_2"], count: .upTo(2))
        XCTAssertEqual(separate, [owner.uuidString, nil])
        let merged = try await ownersVoices(["speaker_1": [0.7, 0.7, 0, 0]], turns: ["speaker_1", "speaker_1"], count: .upTo(1))
        XCTAssertEqual(merged, [nil])
    }

    func testTheImbalanceWarningNamesTheKindOfCountAndDiagnosticsSayIfTheMaximumApplied() async throws {
        func run(known: Int? = nil, maximum: Int? = nil, applied: Bool? = nil) async throws -> (warning: String?, applied: JSONValue?) {
            let transcript = try await process(
                voices: ["speaker_1": [1, 0, 0, 0], "speaker_2": [0, 1, 0, 0]], count: .automatic, participants: nil,
                configuration: .init(
                    knownSpeakerCount: known, maximumSpeakerCount: maximum, clusteringThreshold: 0.6, embeddingExcludeOverlap: true,
                    minimumEmbeddingDurationSeconds: 1, segmentationStepRatio: 0.2, preserveOverlappingIntervals: true,
                    constrainedAssignment: true, warmStartFa: 0.07, warmStartFb: 0.8, maximumVBxIterations: 20
                ),
                diagnostics: .init(
                    heuristicVersion: "fixture", embeddingCount: 100, intervalCount: 2, overlapIntervalCount: 0, occupancies: [],
                    dominantEmbeddingFraction: 0.96, dominantIntervalFraction: 0.99, separationAppearsCollapsed: true,
                    speakerMaximumApplied: applied
                )
            )
            guard case let .object(diagnostics)? = transcript.processingOptions["diarization_diagnostics"] else {
                return (nil, nil)
            }
            return (transcript.warnings.first { $0.code == "transcription.diarization.collapsedOccupancy" }?.message,
                    diagnostics["speaker_maximum_applied"])
        }

        let capped = try await run(maximum: 2, applied: true)
        XCTAssertTrue(try XCTUnwrap(capped.warning).contains("selected maximum"))
        XCTAssertEqual(capped.applied, .boolean(true))
        let unneeded = try await run(maximum: 5, applied: false)
        XCTAssertEqual(unneeded.applied, .boolean(false))
        let exact = try await run(known: 2)
        XCTAssertTrue(try XCTUnwrap(exact.warning).contains("selected speaker count"))
        let automatic = try await run()
        XCTAssertTrue(try XCTUnwrap(automatic.warning).hasPrefix("Automatic"))
        XCTAssertNil(automatic.applied, "nothing to report, as in runs from before the maximum was recorded")
    }

    // MARK: - Fixture

    private func enroll(_ name: String, _ vector: [Float]) async throws -> UUID {
        let format = SpeakerPinnedEmbeddingFormat.self
        let profile = try await library.createProfile(.init(displayName: name))
        _ = try await library.addSignature(profileID: profile.id, draft: .init(
            embeddingVector: vector, embeddingModel: format.model, preprocessingVersion: format.preprocessingVersion,
            normalizationVersion: format.normalizationVersion, transformVersion: format.transformVersion,
            usableSpeechDuration: 20, enrollmentSourceID: "earlier-recording", selectedTimeRanges: [.init(startMs: 0, endMs: 20_000)]
        ))
        return profile.id
    }

    /// Runs the host's stages over what the worker would have written: one
    /// ten-second turn and one word for each entry in `turns`.
    private func process(
        voices: [String: [Float]],
        turns: [String]? = nil,
        count: TranscriptionSpeakerCount,
        participants: [UUID]?,
        microphone: Bool = false,
        configuration: DiarizationRecord.AppliedConfiguration? = nil,
        diagnostics: DiarizationRecord.ClusteringDiagnostics? = nil
    ) async throws -> CanonicalTranscript {
        func write<Value: Encodable>(_ value: Value, _ name: String) throws {
            try JSONEncoder().encode(value).write(to: root.appendingPathComponent(name))
        }
        let turns = turns ?? voices.keys.sorted()
        let duration = Double(max(1, turns.count) * 10)
        let format = SpeakerPinnedEmbeddingFormat.self
        try write(PreparedAudioRecord(preparedAudioPath: "prepared.wav", sourceDurationSeconds: duration, sampleRate: 16_000, channels: 1),
                  TranscriptRunArtifact.prepare)
        try write(ReconciledWordsRecord(words: turns.indices.map { index in
            .init(id: "w\(index)", text: "word", startMs: index * 10_000 + 1_000, endMs: index * 10_000 + 1_500,
                  enclosingStartMs: index * 10_000 + 1_000, enclosingEndMs: index * 10_000 + 1_500)
        }, droppedDuplicateTokenCount: 0, warnings: []), TranscriptRunArtifact.words)
        try write(DiarizationRecord(intervals: turns.enumerated().map { index, speaker in
            .init(speakerID: speaker, startSeconds: Double(index * 10), endSeconds: Double(index * 10 + 10),
                  qualityScore: 1, overlapsAnotherSpeaker: false)
        }, sourceDurationSeconds: duration, engine: nil, configuration: configuration, clusteringDiagnostics: diagnostics),
                  TranscriptRunArtifact.diarization)
        try write(voices.sorted { $0.key < $1.key }.map { speaker, vector in
            WorkerSpeakerEmbeddingRecord(speakerID: speaker, vector: vector, modelID: format.modelID, modelRevision: format.modelRevision,
                                         preprocessingVersion: format.preprocessingVersion, normalizationVersion: format.normalizationVersion)
        }, TranscriptRunArtifact.embeddings)

        let source = root.appendingPathComponent("final.m4a")
        let job = TranscriptionJob(
            request: .init(sourceURL: source, speakerCount: count, microphoneSpeakerPrior: microphone,
                           modelProfileID: "fixture", participantProfileIDs: participants),
            sourceSnapshotURL: source, runDirectoryURL: root, sourceFingerprint: "fixture",
            modelFingerprint: "fixture", configurationFingerprint: "fixture"
        )
        let runner = TranscriptAssemblyStageRunner(speakerLibrary: library)
        _ = try await runner.run(stage: .assembling, job: job)
        _ = try await runner.run(stage: .matchingSpeakers, job: job)
        return try CanonicalTranscriptCodec.decode(Data(contentsOf: root.appendingPathComponent(TranscriptRunArtifact.canonicalTranscript)))
    }
}
