import Foundation
import ScribeAppCore
import Speakers
import XCTest
@testable import Transcription

final class VoiceprintTurnRefinerTests: XCTestCase {
    func testPairedAttributionWithSplitWrongTurnAndOverlap() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let library = try SpeakerProfileStore(directoryURL: root.appending(path: "library"))
        let format = SpeakerPinnedEmbeddingFormat.self
        _ = try await library.setCurrentEmbeddingModel(format.model)
        func enroll(_ name: String, _ vector: [Float]) async throws -> UUID {
            let profile = try await library.createProfile(.init(displayName: name))
            _ = try await library.addSignature(profileID: profile.id, draft: .init(
                embeddingVector: vector, embeddingModel: format.model,
                preprocessingVersion: format.preprocessingVersion,
                normalizationVersion: format.normalizationVersion, transformVersion: format.transformVersion,
                usableSpeechDuration: 20, enrollmentSourceID: "different-recording",
                selectedTimeRanges: [.init(startMs: 0, endMs: 20_000)]
            ))
            return profile.id
        }

        let aliceVector: [Float] = [1, 0, 0, 0]
        let benVector: [Float] = [0, 1, 0, 0]
        let silentVector: [Float] = [0, 0, 1, 0]
        let unknownVector: [Float] = [0, 0, 0, 1]
        let alice = try await enroll("Alice", aliceVector)
        let ben = try await enroll("Ben", benVector)
        let silent = try await enroll("Silent", silentVector)

        let turns = [
            interval("speaker_1", 0, 4), interval("speaker_2", 5, 9), interval("speaker_3", 10, 14),
            interval("speaker_2", 15, 19), interval("speaker_4", 20, 24),
            interval("speaker_2", 25, 29, overlaps: true), interval("speaker_3", 27, 31, overlaps: true),
            interval("speaker_4", 32, 36), interval("speaker_4", 37, 41),
        ]
        let diarization = DiarizationRecord(
            intervals: turns, sourceDurationSeconds: 42, engine: nil, configuration: nil, clusteringDiagnostics: nil
        )
        let readouts = [
            ("split", 1_000), ("original", 6_000), ("unlisted", 11_000), ("wrong", 16_000), ("unknown", 21_000),
            ("overlap", 28_000), ("conflicting", 33_000), ("repeated", 38_000),
        ]
        let words = readouts.map { word, start in
            ReconciledWordsRecord.Word(id: word, text: word, startMs: start, endMs: start + 300,
                                       enclosingStartMs: start, enclosingEndMs: start + 300)
        }
        func write<T: Encodable>(_ value: T, _ name: String) throws {
            try JSONEncoder().encode(value).write(to: root.appending(path: name))
        }
        let source = root.appending(path: "labeled-fixture.wav")
        try write(PreparedAudioRecord(preparedAudioPath: source.path, sourceDurationSeconds: 42, sampleRate: 16_000, channels: 1),
                  TranscriptRunArtifact.prepare)
        try write(diarization, TranscriptRunArtifact.diarization)
        try write(ReconciledWordsRecord(words: words, droppedDuplicateTokenCount: 0, warnings: []), TranscriptRunArtifact.words)

        func windows(_ index: Int, _ first: [Float], _ second: [Float], overlapping: Bool = false) -> [SpeakerTurnEmbedding] {
            let start = turns[index].startSeconds
            let secondStart = start + (overlapping ? 1 : 2)
            return [
                .init(intervalIndex: index, startSeconds: start, endSeconds: start + 2, vector: first),
                .init(intervalIndex: index, startSeconds: secondStart, endSeconds: secondStart + 2, vector: second),
            ]
        }
        let centroids = [aliceVector, aliceVector, benVector, unknownVector].enumerated().map { index, vector in
            WorkerSpeakerEmbeddingRecord(
                speakerID: "speaker_\(index + 1)", vector: vector, modelID: format.modelID,
                modelRevision: format.modelRevision, preprocessingVersion: format.preprocessingVersion,
                normalizationVersion: format.normalizationVersion
            )
        }
        var excerpts = centroids
        excerpts[0].turnEmbeddings = windows(0, aliceVector, aliceVector) + windows(3, benVector, benVector)
            + windows(5, benVector, benVector)
        excerpts[1].turnEmbeddings = windows(1, aliceVector, aliceVector)
        excerpts[2].turnEmbeddings = windows(2, benVector, benVector)
        excerpts[3].turnEmbeddings = windows(4, unknownVector, unknownVector) + windows(7, aliceVector, benVector)
            + windows(8, aliceVector, aliceVector, overlapping: true)

        let runner = TranscriptAssemblyStageRunner(speakerLibrary: library)
        func run(with embeddings: [WorkerSpeakerEmbeddingRecord], participants: [UUID]?,
                 count: TranscriptionSpeakerCount = .automatic) async throws -> CanonicalTranscript {
            let job = TranscriptionJob(
                request: .init(sourceURL: source, speakerCount: count, modelProfileID: "fixture", participantProfileIDs: participants),
                sourceSnapshotURL: source, runDirectoryURL: root, sourceFingerprint: "fixture",
                modelFingerprint: "fixture", configurationFingerprint: "fixture"
            )
            try write(embeddings, TranscriptRunArtifact.embeddings)
            _ = try await runner.run(stage: .assembling, job: job)
            _ = try await runner.run(stage: .matchingSpeakers, job: job)
            let data = try Data(contentsOf: root.appending(path: TranscriptRunArtifact.canonicalTranscript))
            return try CanonicalTranscriptCodec.decode(data)
        }
        func rows(_ transcript: CanonicalTranscript) -> [String: TranscriptSegment] {
            Dictionary(uniqueKeysWithValues: transcript.segments.map { ($0.text, $0) })
        }
        func identity(_ transcript: CanonicalTranscript, _ text: String) -> String? {
            let id = rows(transcript)[text]?.effectiveSpeakerID
            return transcript.speakers.first { $0.id == id }?.profileID
        }
        let expected = ["original": alice, "split": alice, "unlisted": ben, "wrong": ben]
        func errors(_ transcript: CanonicalTranscript) -> Int {
            expected.filter { identity(transcript, $0.key) != $0.value.uuidString }.count
        }

        let baseline = try await run(with: centroids, participants: nil)
        XCTAssertEqual(errors(baseline), 1)
        XCTAssertEqual(baseline.speakers.count, 4)
        for selection: [UUID]? in [nil, [], [alice, silent]] {
            let refined = try await run(with: excerpts, participants: selection)
            XCTAssertEqual(errors(refined), 0)
            XCTAssertEqual(refined.speakers.count, 3)
            XCTAssertEqual(rows(refined)["original"]?.speakerID, rows(refined)["split"]?.speakerID)
            XCTAssertEqual(rows(refined)["unlisted"]?.speakerID, rows(refined)["wrong"]?.speakerID)
            for unknown in ["unknown", "conflicting", "repeated"] {
                XCTAssertNil(identity(refined, unknown))
            }
            XCTAssertFalse(refined.speakers.contains { $0.profileID == silent.uuidString })
            let overlap = try XCTUnwrap(rows(refined)["overlap"])
            let baselineOverlap = try XCTUnwrap(rows(baseline)["overlap"])
            XCTAssertTrue(overlap.overlap)
            XCTAssertEqual(overlap.startMs, baselineOverlap.startMs)
            XCTAssertEqual(overlap.endMs, baselineOverlap.endMs)
            XCTAssertEqual(identity(refined, "overlap"), identity(baseline, "overlap"))
            XCTAssertEqual(rows(refined).mapValues(\.startMs), rows(baseline).mapValues(\.startMs))
            XCTAssertEqual(rows(refined).mapValues(\.endMs), rows(baseline).mapValues(\.endMs))
        }
        // A maximum is not a target: split voices still merge, and turns only
        // move between voices the diarizer already found.
        for maximum in [4, 6] {
            let capped = try await run(with: excerpts, participants: [], count: .upTo(maximum))
            XCTAssertEqual(capped.speakers.count, 3)
            XCTAssertEqual(errors(capped), 0)
        }
        let exactCount = try await run(with: excerpts, participants: [], count: .known(4))
        XCTAssertEqual(exactCount.speakers.count, 4)
        XCTAssertEqual(errors(exactCount), 0)
    }

    private func interval(_ speaker: String, _ start: Double, _ end: Double, overlaps: Bool = false) -> DiarizationRecord.Interval {
        .init(speakerID: speaker, startSeconds: start, endSeconds: end,
              qualityScore: 1, overlapsAnotherSpeaker: overlaps)
    }
}
