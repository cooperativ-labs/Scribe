import Foundation
import ScribeAppCore
import XCTest
import Vocabulary
@testable import Transcription

final class TranscriptionCoordinatorTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Scribe Coordinator \(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testRecoveryAtEveryStageResumesOnlyMissingStages() async throws {
        let source = root.appendingPathComponent("source.flac")
        try Data("audio bytes".utf8).write(to: source)
        let request = TranscriptionRequest(sourceURL: source, modelProfileID: "parakeet-v3")
        let fingerprint = try ImportFingerprint(fileAt: source, configuration: .init(modelProfileID: request.modelProfileID))
        let modelFingerprint = FileContentHash.sha256(of: Data(request.modelProfileID.utf8))

        for (index, interruptedStage) in TranscriptionJobState.processingStages.enumerated() {
            let store = root.appendingPathComponent("store-\(interruptedStage.rawValue)", isDirectory: true)
            let run = store
                .appendingPathComponent("meeting--\(fingerprint.sourceID)", isDirectory: true)
                .appendingPathComponent("runs", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let checkpoints = Dictionary(uniqueKeysWithValues: TranscriptionJobState.processingStages.prefix(index).map { stage in
                (stage, TranscriptionStageCheckpoint(
                    stage: stage,
                    sourceFingerprint: fingerprint.contentHash,
                    modelFingerprint: modelFingerprint,
                    configurationFingerprint: fingerprint.configurationHash
                ))
            })
            let interrupted = TranscriptionJob(
                request: request,
                sourceSnapshotURL: source,
                runDirectoryURL: run,
                sourceFingerprint: fingerprint.contentHash,
                modelFingerprint: modelFingerprint,
                configurationFingerprint: fingerprint.configurationHash,
                state: interruptedStage,
                checkpoints: checkpoints
            )
            try write(interrupted)

            let runner = RecordingRunner()
            let coordinator = try TranscriptionCoordinator(
                configuration: .init(transcriptStoreURL: store),
                stageRunner: runner
            )
            let pendingIDs = await coordinator.pendingJobs().map(\.id)
            XCTAssertEqual(pendingIDs, [interrupted.id], "\(interruptedStage) must recover at launch")
            await coordinator.runPending()

            let recoveredJob = await coordinator.job(id: interrupted.id)
            let completed = try XCTUnwrap(recoveredJob)
            XCTAssertEqual(completed.state, .complete, "\(interruptedStage)")
            let executed = await runner.stages()
            XCTAssertEqual(executed, Array(TranscriptionJobState.processingStages.dropFirst(index)), "\(interruptedStage) duplicated a checkpoint")
        }
    }

    func testRelaunchWithIndexedJobRecoversItOnce() async throws {
        // A queued job is both listed in the queue index and discoverable in
        // its run directory; launch must merge the two, not trap on the id.
        let store = root.appendingPathComponent("Meeting Transcripts", isDirectory: true)
        let source = root.appendingPathComponent("meeting.flac")
        try Data("audio bytes".utf8).write(to: source)
        let first = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: store),
            scheduler: TestScheduler(captureActive: true),
            stageRunner: RecordingRunner()
        )
        let job = try await first.enqueue(.init(sourceURL: source, modelProfileID: "parakeet-v3"))

        let relaunched = try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: store), stageRunner: RecordingRunner())
        let pendingIDs = await relaunched.pendingJobs().map(\.id)
        XCTAssertEqual(pendingIDs, [job.id])
    }

    func testExplicitRecoveryMergesIndexedAndDiscoveredJobs() async throws {
        struct QueueIndex: Codable {
            let schemaVersion: Int
            let jobFileURLs: [URL]
        }

        let store = root.appendingPathComponent("Meeting Transcripts", isDirectory: true)
        let configuration = TranscriptionCoordinator.Configuration(transcriptStoreURL: store)
        let coordinator = try TranscriptionCoordinator(configuration: configuration, stageRunner: RecordingRunner())
        let source = root.appendingPathComponent("meeting.flac")
        let request = TranscriptionRequest(sourceURL: source, modelProfileID: "parakeet-v3")
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let jobs = [
            "indexed-only",
            "Meeting Transcripts/meeting--indexed/runs/duplicate",
            "Meeting Transcripts/meeting--unindexed/runs/discovered",
        ].enumerated().map { index, directory in
            TranscriptionJob(
                request: request,
                sourceSnapshotURL: source,
                runDirectoryURL: root.appendingPathComponent(directory),
                sourceFingerprint: "source",
                modelFingerprint: "model",
                configurationFingerprint: "configuration",
                state: .transcribing,
                createdAt: createdAt.addingTimeInterval(Double(index))
            )
        }
        for job in jobs { try write(job) }
        let index = QueueIndex(schemaVersion: 1, jobFileURLs: Array(jobs.prefix(2).map(\.jobFileURL)))
        try JSONEncoder().encode(index).write(to: configuration.queueFileURL)

        let recovered = try await coordinator.recoverPendingJobs()
        XCTAssertEqual(recovered.map(\.id), jobs.map(\.id))
        XCTAssertEqual(recovered.map(\.state), [.queued, .queued, .queued])
        let pending = await coordinator.pendingJobs()
        XCTAssertEqual(pending.map(\.id), jobs.map(\.id))
        let savedIndex = try JSONDecoder().decode(QueueIndex.self, from: Data(contentsOf: configuration.queueFileURL))
        XCTAssertEqual(savedIndex.jobFileURLs, jobs.map(\.jobFileURL))
    }

    func testExplicitRecoveryLeavesTheActiveStageAlone() async throws {
        let store = root.appendingPathComponent("Meeting Transcripts", isDirectory: true)
        let source = root.appendingPathComponent("meeting.flac")
        try Data("audio bytes".utf8).write(to: source)
        let runner = RecoveryCheckingRunner()
        let coordinator = try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: store), stageRunner: runner)
        await runner.connect(to: coordinator)
        let job = try await coordinator.enqueue(.init(sourceURL: source, modelProfileID: "parakeet-v3"))

        await coordinator.runPending()

        let stateAfterRecovery = await runner.stateAfterRecovery
        let completed = await coordinator.job(id: job.id)
        XCTAssertEqual(stateAfterRecovery, .preparing)
        XCTAssertEqual(completed?.state, .complete)
    }

    func testActiveCaptureDefersQueuedWorkUntilItEnds() async throws {
        let store = root.appendingPathComponent("Meeting Transcripts", isDirectory: true)
        let source = root.appendingPathComponent("meeting.flac")
        try Data("audio bytes".utf8).write(to: source)
        let scheduler = TestScheduler(captureActive: true)
        let runner = RecordingRunner()
        let coordinator = try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: store), scheduler: scheduler, stageRunner: runner)
        let job = try await coordinator.enqueue(.init(sourceURL: source, modelProfileID: "parakeet-v3"))

        await coordinator.runPending()
        let deferredStages = await runner.stages()
        let deferredState = await coordinator.job(id: job.id)?.state
        XCTAssertEqual(deferredStages, [])
        XCTAssertEqual(deferredState, .queued)

        await scheduler.setCaptureActive(false)
        await coordinator.runPending()
        let completedState = await coordinator.job(id: job.id)?.state
        let finishedStages = await runner.stages()
        XCTAssertEqual(completedState, .complete)
        XCTAssertEqual(finishedStages, TranscriptionJobState.processingStages)
    }

    func testRetryCreatesNewRunAndReusesCompatibleCheckpoints() async throws {
        let store = root.appendingPathComponent("Meeting Transcripts", isDirectory: true)
        let source = root.appendingPathComponent("meeting.flac")
        try Data("audio bytes".utf8).write(to: source)
        let runner = RecordingRunner(failingAt: .diarizing)
        let coordinator = try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: store), stageRunner: runner)
        let original = try await coordinator.enqueue(.init(sourceURL: source, modelProfileID: "parakeet-v3"))
        await coordinator.runPending()
        let originalState = await coordinator.job(id: original.id)?.state
        XCTAssertEqual(originalState, .failed)

        let retry = try await coordinator.retry(jobID: original.id)
        XCTAssertNotEqual(retry.runID, original.runID)
        XCTAssertEqual(Set(retry.checkpoints.keys), Set([.preparing, .transcribing, .reconcilingTimings]))
        XCTAssertEqual(retry.retryOfRunID, original.runID)
    }

    func testReprocessWithKnownSpeakerCountCreatesAnIndependentUncheckpointedRun() async throws {
        let store = root.appendingPathComponent("Meeting Transcripts", isDirectory: true)
        let source = root.appendingPathComponent("meeting.flac")
        try Data("audio bytes".utf8).write(to: source)
        let coordinator = try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: store), stageRunner: RecordingRunner())
        let original = try await coordinator.enqueue(.init(sourceURL: source, speakerCount: .automatic, modelProfileID: "parakeet-v3"))
        let revised = try await coordinator.reprocess(original, speakerCount: .known(2))

        XCTAssertNotEqual(revised.runID, original.runID)
        XCTAssertEqual(revised.retryOfRunID, original.runID)
        XCTAssertEqual(revised.request.speakerCount, .known(2))
        XCTAssertEqual(revised.sourceSnapshotURL, original.sourceSnapshotURL, "Reprocessing must retain the source-relative timeline, including leading silence.")
        XCTAssertNotEqual(revised.configurationFingerprint, original.configurationFingerprint)
        XCTAssertTrue(revised.checkpoints.isEmpty, "A changed diarization constraint invalidates every old checkpoint.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.jobFileURL.path), "The prior run, including review edits, stays on disk.")
    }

    func testSourceEvidenceSurvivesFreshRunAndCanBeEnabledAfterRecording() async throws {
        let source = root.appendingPathComponent("meeting.flac")
        try Data("audio bytes".utf8).write(to: source)
        let coordinator = try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: root.appendingPathComponent("store")), stageRunner: RecordingRunner())
        let original = try await coordinator.enqueue(.init(sourceURL: source, modelProfileID: "default"))
        let timeline = SourceEnergyTimeline(windows: [.init(startMs: 0, endMs: 100, microphonePower: 0.1, systemPower: 0)])
        try SourceEnergyCheckpoint.write(timeline, in: original.runDirectoryURL)
        let revised = try await coordinator.reprocess(original, speakerCount: .automatic, microphoneSpeakerPrior: true)
        XCTAssertEqual(revised.request.microphoneSpeakerPrior, true)
        XCTAssertNotEqual(original.configurationFingerprint, revised.configurationFingerprint)
        let data = try Data(contentsOf: revised.runDirectoryURL.appendingPathComponent("source-energy.json"))
        XCTAssertEqual(try JSONDecoder().decode(SourceEnergyTimeline.self, from: data), timeline)
        try FileManager.default.removeItem(at: source)
        let disabled = try await coordinator.retranscribe(revised, modelProfileID: "new", speakerCount: .automatic, microphoneSpeakerPrior: false)
        XCTAssertNotEqual(disabled.request.microphoneSpeakerPrior, true)
        XCTAssertEqual(try Data(contentsOf: disabled.runDirectoryURL.appendingPathComponent("source-energy.json")), data)
    }

    func testRetranscribeUsesCurrentModelProfileAndLeavesPriorRunIntact() async throws {
        let store = root.appendingPathComponent("Meeting Transcripts", isDirectory: true)
        let source = root.appendingPathComponent("meeting.flac")
        try Data("audio bytes".utf8).write(to: source)
        let coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: store),
            stageRunner: RecordingRunner(),
            vocabularySnapshot: { .init(revision: "vocab-current", terms: []) }
        )
        let original = try await coordinator.enqueue(.init(
            sourceURL: source,
            speakerCount: .automatic,
            vocabularyRevision: "vocab-old",
            modelProfileID: "parakeet-v2"
        ))
        let revised = try await coordinator.retranscribe(
            original,
            modelProfileID: "parakeet-v3",
            speakerCount: .known(3)
        )

        XCTAssertNotEqual(revised.runID, original.runID)
        XCTAssertEqual(revised.retryOfRunID, original.runID)
        XCTAssertEqual(revised.request.modelProfileID, "parakeet-v3")
        XCTAssertEqual(revised.request.speakerCount, .known(3))
        XCTAssertNil(revised.request.vocabularyRevision, "Unset revision lets enqueue record the glossary in force now.")
        XCTAssertEqual(revised.vocabularySnapshot?.revision, "vocab-current")
        XCTAssertEqual(revised.sourceSnapshotURL, original.sourceSnapshotURL)
        XCTAssertTrue(revised.checkpoints.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.jobFileURL.path))
        XCTAssertNotEqual(revised.modelFingerprint, original.modelFingerprint)
        XCTAssertNotEqual(revised.configurationFingerprint, original.configurationFingerprint)
    }

    func testCancellationAtABoundaryKeepsAlreadyCommittedCheckpoints() async throws {
        let store = root.appendingPathComponent("Meeting Transcripts", isDirectory: true)
        let source = root.appendingPathComponent("meeting.flac")
        try Data("audio bytes".utf8).write(to: source)
        let runner = BoundaryCancellingRunner(after: .transcribing)
        let coordinator = try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: store), stageRunner: runner)
        await runner.connect(to: coordinator)
        let job = try await coordinator.enqueue(.init(sourceURL: source, modelProfileID: "parakeet-v3"))

        await coordinator.runPending()

        let persistedJob = await coordinator.job(id: job.id)
        let saved = try XCTUnwrap(persistedJob)
        XCTAssertEqual(saved.state, .cancelled)
        XCTAssertEqual(Set(saved.checkpoints.keys), Set([.preparing, .transcribing]))
        XCTAssertNil(saved.failure)
    }

    func testVocabularySnapshotSurvivesEditsRetryRecoveryAndReprocessing() async throws {
        let source = root.appendingPathComponent("snapshot.flac")
        try Data("snapshot audio".utf8).write(to: source)
        let vocabStore = try VocabularyStore(directoryURL: root.appendingPathComponent("Vocabulary"))
        try vocabStore.addTerm("Livmarli", aliases: ["Liv Mali"])
        let pack = try vocabStore.addPack(named: "Client")
        try vocabStore.addTerm("Clear Comply", aliases: ["clearcomply"], listID: pack.id)
        let originalSnapshot = try vocabStore.load().snapshot
        let coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: root.appendingPathComponent("transcripts")),
            stageRunner: RecordingRunner(), vocabularySnapshot: { try vocabStore.load().snapshot }
        )
        let queued = try await coordinator.enqueue(.init(sourceURL: source, modelProfileID: "parakeet-v3"))
        XCTAssertEqual(queued.vocabularySnapshot, originalSnapshot)
        let disk = try JSONDecoder().decode(VocabularySnapshot.self, from: Data(contentsOf: queued.runDirectoryURL.appendingPathComponent("vocabulary.json")))
        XCTAssertEqual(disk, originalSnapshot)
        try vocabStore.addTerm("NVIDIA")
        let retry = try await coordinator.retry(jobID: queued.id)
        XCTAssertEqual(retry.vocabularySnapshot, originalSnapshot)
        XCTAssertEqual(retry.configurationFingerprint, queued.configurationFingerprint)
        let reprocessed = try await coordinator.reprocess(queued, speakerCount: .known(2))
        XCTAssertEqual(reprocessed.vocabularySnapshot, originalSnapshot)
        let fresh = try await coordinator.retranscribe(queued, modelProfileID: "parakeet-v3", speakerCount: .automatic)
        XCTAssertEqual(fresh.vocabularySnapshot, try vocabStore.load().snapshot)
        XCTAssertNotEqual(fresh.configurationFingerprint, queued.configurationFingerprint)
        let restored = try TranscriptionCoordinator(configuration: .init(transcriptStoreURL: root.appendingPathComponent("transcripts")), stageRunner: RecordingRunner())
        let recovered = await restored.job(id: queued.id)
        XCTAssertEqual(recovered?.vocabularySnapshot, originalSnapshot)
    }

    private func write(_ job: TranscriptionJob) throws {
        try FileManager.default.createDirectory(at: job.runDirectoryURL, withIntermediateDirectories: true)
        try TranscriptionJobCodec.encode(job).write(to: job.jobFileURL)
    }
}

private actor RecordingRunner: TranscriptionStageRunning {
    private var executed: [TranscriptionJobState] = []
    private let failingAt: TranscriptionJobState?

    init(failingAt: TranscriptionJobState? = nil) { self.failingAt = failingAt }

    func run(stage: TranscriptionJobState, job: TranscriptionJob) async throws -> TranscriptionStageOutput {
        executed.append(stage)
        if stage == failingAt { throw TestFailure() }
        return .init()
    }

    func stages() -> [TranscriptionJobState] { executed }
}

private struct TestFailure: LocalizedError { var errorDescription: String? { "intentional test failure" } }

private actor RecoveryCheckingRunner: TranscriptionStageRunning {
    private weak var coordinator: TranscriptionCoordinator?
    private(set) var stateAfterRecovery: TranscriptionJobState?

    func connect(to coordinator: TranscriptionCoordinator) { self.coordinator = coordinator }

    func run(stage: TranscriptionJobState, job: TranscriptionJob) async throws -> TranscriptionStageOutput {
        if stage == .preparing, let coordinator {
            _ = try await coordinator.recoverPendingJobs()
            stateAfterRecovery = await coordinator.job(id: job.id)?.state
        }
        return .init()
    }
}

private actor BoundaryCancellingRunner: TranscriptionStageRunning {
    private let cancellationStage: TranscriptionJobState
    private var coordinator: TranscriptionCoordinator?

    init(after cancellationStage: TranscriptionJobState) { self.cancellationStage = cancellationStage }
    func connect(to coordinator: TranscriptionCoordinator) { self.coordinator = coordinator }

    func run(stage: TranscriptionJobState, job: TranscriptionJob) async throws -> TranscriptionStageOutput {
        if stage == cancellationStage, let coordinator { try? await coordinator.cancel(jobID: job.id) }
        return .init()
    }
}

private actor TestScheduler: ProcessingScheduler {
    private var captureActive: Bool

    init(captureActive: Bool) { self.captureActive = captureActive }
    func setCaptureActive(_ active: Bool) { captureActive = active }
    func isCaptureActive() async -> Bool { captureActive }
    func requestDeferral(for job: ProcessingJobDescriptor) async -> ProcessingJobDeferral {
        captureActive ? .deferUntilCaptureEnds : .startNow
    }
    func jobControlSignals(for jobID: UUID) async -> AsyncStream<ProcessingJobControlSignal> { AsyncStream { _ in } }
}
