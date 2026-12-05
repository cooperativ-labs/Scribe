import ScribeInference
@preconcurrency import AVFoundation
import Foundation
import ScribeAppCore
import ScribeFileHash

/// Runs one transcription request as independently committed checkpoints.
///
/// The worker deliberately writes a checkpoint only after a stage has returned
/// successfully.  This makes a process termination during a later stage safe:
/// the host can use every earlier result without having to distinguish a
/// partially-written JSON file from a valid one.
public struct WorkerJobRunner: Sendable {
    public struct Configuration: Sendable {
        public let manifestURL: URL
        public let modelsDirectory: URL

        public init(manifestURL: URL, modelsDirectory: URL) {
            self.manifestURL = manifestURL
            self.modelsDirectory = modelsDirectory
        }
    }

    public enum Error: Swift.Error, LocalizedError, Sendable {
        case missingValue(String)
        case invalidPath(String)
        case invalidSpeakerCount
        case unsafeTestMode

        public var errorDescription: String? {
            switch self {
            case let .missingValue(name): "Missing required job value \(name)."
            case let .invalidPath(message): message
            case .invalidSpeakerCount: "Speaker count must be a positive integer; choose either exact or maximum."
            case .unsafeTestMode: "The deterministic test pipeline is disabled outside the worker test environment."
            }
        }
    }

    public typealias Emitter = @Sendable (WorkerEnvelope) -> Void
    public typealias CancellationCheck = @Sendable () -> Bool

    public let configuration: Configuration

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    /// Emits progress and stage-result envelopes as each durable checkpoint is
    /// committed. The final envelope is either `complete` or a structured
    /// error; no transcript-sized value is returned over stdout.
    public func run(
        requestID: String,
        payload: [String: JSONValue],
        isCancelled: @escaping CancellationCheck,
        emit: @escaping Emitter
    ) async {
        do {
            let job = try Job(payload: payload)
            let manifest = try ModelManifest.loadValidated(
                from: configuration.manifestURL,
                modelsDirectory: configuration.modelsDirectory
            )

            try FileManager.default.createDirectory(at: job.runDirectory, withIntermediateDirectories: true)
            let prepare = try await runPrepare(job: job, requestID: requestID, isCancelled: isCancelled, emit: emit)
            try stopIfCancelled(afterStage: "prepare", isCancelled: isCancelled)

            let transcript = try await runTranscription(job: job, prepared: prepare, manifest: manifest, requestID: requestID, isCancelled: isCancelled, emit: emit)
            _ = transcript // Its durable checkpoint is the handoff to later host stages.
            try stopIfCancelled(afterStage: "transcribe", isCancelled: isCancelled)

            let diarization = try await runDiarization(job: job, prepared: prepare, manifest: manifest, requestID: requestID, isCancelled: isCancelled, emit: emit)
            try stopIfCancelled(afterStage: "diarize", isCancelled: isCancelled)

            try await runEmbedding(job: job, diarization: diarization, requestID: requestID, isCancelled: isCancelled, emit: emit)
            try stopIfCancelled(afterStage: "embed", isCancelled: isCancelled)
            emit(stageResult(requestID: requestID, stage: "complete", status: "complete"))
        } catch let cancellation as Cancellation {
            emit(WorkerEnvelope.error(requestID: requestID, code: "cancelled", message: cancellation.localizedDescription, details: .object([
                "stage": .string(cancellation.afterStage),
                "checkpointsPreserved": .boolean(true),
            ])))
        } catch let setup as ModelSetupError {
            emit(WorkerEnvelope.error(requestID: requestID, code: "model_setup_incomplete", message: setup.localizedDescription))
        } catch {
            emit(WorkerEnvelope.error(requestID: requestID, code: "job_failed", message: error.localizedDescription))
        }
    }

    private func runPrepare(job: Job, requestID: String, isCancelled: @escaping CancellationCheck, emit: @escaping Emitter) async throws -> PreparedStage {
        emit(progress(requestID: requestID, stage: "prepare", state: "started"))
        let preparedURL = job.runDirectory.appending(path: "prepared.wav")
        let sourceDuration = try PreparedAudio.prepare(source: job.sourceURL, destination: preparedURL)
        let result = PreparedStage(preparedAudioPath: preparedURL.path, sourceDurationSeconds: sourceDuration, sampleRate: 16_000, channels: 1)
        try commit(result, to: job.runDirectory.appending(path: "prepare.json"))
        emit(stageResult(requestID: requestID, stage: "prepare", resultURL: job.runDirectory.appending(path: "prepare.json")))
        try await testPauseIfNeeded(job)
        try testCrashIfNeeded(job, during: "prepare")
        return result
    }

    private func runTranscription(job: Job, prepared: PreparedStage, manifest: ModelManifest, requestID: String, isCancelled: @escaping CancellationCheck, emit: @escaping Emitter) async throws -> ParakeetAdapter.Transcript {
        emit(progress(requestID: requestID, stage: "transcribe", state: "started"))
        try testCrashIfNeeded(job, during: "transcribe")
        let result: ParakeetAdapter.Transcript
        if job.testMode {
            result = ParakeetAdapter.Transcript(text: "fixture transcript", tokens: [], sourceDurationSeconds: prepared.sourceDurationSeconds, processingTimeSeconds: 0, usedChunkedProcessing: false, timestampUnit: "seconds")
        } else {
            // The adapter's manager and Core ML models are scoped to this call.
            // Returning only its value releases the ASR model set before VBx loads.
            result = try await ParakeetAdapter(manifest: manifest, modelsDirectory: configuration.modelsDirectory).transcribe(fileURL: URL(fileURLWithPath: prepared.preparedAudioPath), vocabulary: try WorkerVocabularySnapshot.load(in: job.runDirectory, path: job.vocabularyPath))
        }
        let resultURL = job.runDirectory.appending(path: "transcript.json")
        try commit(result, to: resultURL)
        emit(stageResult(requestID: requestID, stage: "transcribe", resultURL: resultURL))
        try await testPauseIfNeeded(job)
        return result
    }

    private func runDiarization(job: Job, prepared: PreparedStage, manifest: ModelManifest, requestID: String, isCancelled: @escaping CancellationCheck, emit: @escaping Emitter) async throws -> OfflineDiarizationAdapter.Result {
        emit(progress(requestID: requestID, stage: "diarize", state: "started"))
        try testCrashIfNeeded(job, during: "diarize")
        let result: OfflineDiarizationAdapter.Result
        var controlIntervals: [OfflineDiarizationAdapter.SpeakerInterval]?
        var voiceWindows: [SpeakerMarginWindow]?
        if job.testMode {
            result = OfflineDiarizationAdapter.Result(
                intervals: [],
                embeddings: [.init(speakerID: "speaker_1", vector: [1, 0], modelID: "test", modelRevision: "test", preprocessingVersion: "test", normalizationVersion: "l2-unit-v1")],
                sourceDurationSeconds: prepared.sourceDurationSeconds,
                usedDiskBackedAudio: false,
                timings: nil,
                engine: .init(runtime: "test", runtimeRevision: "test", modelRevision: "test"),
                configuration: .init(
                    knownSpeakerCount: job.knownSpeakerCount,
                    maximumSpeakerCount: job.maximumSpeakerCount,
                    minimumGapDurationSeconds: 0.1,
                    minimumSegmentDurationSeconds: 0,
                    clusteringThreshold: 0.6,
                    embeddingExcludeOverlap: true,
                    minimumEmbeddingDurationSeconds: 1,
                    segmentationStepRatio: 0.2,
                    preserveOverlappingIntervals: true,
                    constrainedAssignment: true,
                    warmStartFa: 0.07,
                    warmStartFb: 0.8,
                    maximumVBxIterations: 20
                ),
                clusteringDiagnostics: .init(
                    heuristicVersion: "dominant-occupancy-v1",
                    embeddingCount: 0,
                    intervalCount: 0,
                    overlapIntervalCount: 0,
                    occupancies: [],
                    dominantEmbeddingFraction: nil,
                    dominantIntervalFraction: nil,
                    separationAppearsCollapsed: false
                )
            )
        } else {
            let adapter = OfflineDiarizationAdapter(
                manifest: manifest,
                modelsDirectory: configuration.modelsDirectory,
                configuration: .init(knownSpeakerCount: job.knownSpeakerCount, maximumSpeakerCount: job.maximumSpeakerCount)
            )
            let audio = URL(fileURLWithPath: prepared.preparedAudioPath)
            if job.usesShortTurns {
                let variants = try await adapter.shortTurnVariants(fileURL: audio,
                    outputFloors: [1, MeetingAttributionPolicy.outputFloorSeconds], verifyChunkIdentity: false,
                    includeTurnEmbeddings: job.includeTurnEmbeddings)
                controlIntervals = variants[0].result.intervals
                result = variants[1].result
                voiceWindows = Self.marginWindows(variants[1])
            } else {
                result = try await adapter.diarize(fileURL: audio, includeTurnEmbeddings: job.includeTurnEmbeddings)
            }
        }
        let checkpoint = DiarizationStage(
            controlIntervals: controlIntervals, voiceWindows: voiceWindows,
            intervals: result.intervals,
            sourceDurationSeconds: result.sourceDurationSeconds,
            usedDiskBackedAudio: result.usedDiskBackedAudio,
            timings: result.timings,
            engine: result.engine,
            configuration: result.configuration,
            clusteringDiagnostics: result.clusteringDiagnostics
        )
        let resultURL = job.runDirectory.appending(path: "diarization.json")
        try commit(checkpoint, to: resultURL)
        emit(stageResult(requestID: requestID, stage: "diarize", resultURL: resultURL))
        try await testPauseIfNeeded(job)
        return result
    }

    private static func marginWindows(_ variant: OfflineDiarizationAdapter.ShortTurnVariant) -> [SpeakerMarginWindow] {
        let centers = variant.result.embeddings
        guard centers.count >= 2 else { return [] }
        return variant.chunkEmbeddings.compactMap { chunk in
            let vector = chunk.embedding256
            let length = sqrt(vector.reduce(0.0) { $0 + Double($1) * Double($1) })
            guard length.isFinite, length > 0 else { return nil }
            let scores = centers.compactMap { center -> (String, Double)? in
                guard center.vector.count == vector.count else { return nil }
                // SpeakerEmbedding.vector is L2-normalized by the adapter.
                let dot = zip(vector, center.vector).reduce(0.0) { $0 + Double($1.0) * Double($1.1) }
                return (center.speakerID, dot / length)
            }.sorted { $0.1 > $1.1 }
            guard scores.count == centers.count else { return nil }
            var margins: [String: Double] = [:]
            for (index, score) in scores.enumerated() {
                margins[score.0] = score.1 - scores[index == 0 ? 1 : 0].1
            }
            return SpeakerMarginWindow(startSeconds: Double(chunk.startTimeSeconds),
                                       endSeconds: Double(chunk.endTimeSeconds), margins: margins)
        }
    }

    private func runEmbedding(job: Job, diarization: OfflineDiarizationAdapter.Result, requestID: String, isCancelled: @escaping CancellationCheck, emit: @escaping Emitter) async throws {
        emit(progress(requestID: requestID, stage: "embed", state: "started"))
        try testCrashIfNeeded(job, during: "embed")
        let resultURL = job.runDirectory.appending(path: "embeddings.json")
        try commit(diarization.embeddings, to: resultURL)
        emit(stageResult(requestID: requestID, stage: "embed", resultURL: resultURL))
        try await testPauseIfNeeded(job)
    }

    private func stopIfCancelled(afterStage: String, isCancelled: CancellationCheck) throws {
        guard !isCancelled() else { throw Cancellation(afterStage: afterStage) }
    }

    private func progress(requestID: String, stage: String, state: String) -> WorkerEnvelope {
        WorkerEnvelope(kind: .progress, requestID: requestID, payload: .object(["stage": .string(stage), "state": .string(state)]))
    }

    private func stageResult(requestID: String, stage: String, status: String = "complete", resultURL: URL? = nil) -> WorkerEnvelope {
        var payload: [String: JSONValue] = ["stage": .string(stage), "status": .string(status)]
        if let resultURL {
            payload["resultPath"] = .string(resultURL.lastPathComponent)
            let checksum = try? FileSHA256.hash(at: resultURL)
            payload["sha256"] = .string(checksum?.digest ?? "unavailable")
        }
        return WorkerEnvelope(kind: .stageResult, requestID: requestID, payload: .object(payload))
    }

    private func commit<T: Encodable>(_ value: T, to destination: URL) throws {
        let data = try JSONEncoder.workerCheckpoint.encode(value)
        try AtomicReplaceFileWriter().write(data, to: destination)
    }

    private func testPauseIfNeeded(_ job: Job) async throws {
        guard job.testStageDelayMilliseconds > 0 else { return }
        try await Task.sleep(for: .milliseconds(job.testStageDelayMilliseconds))
    }

    private func testCrashIfNeeded(_ job: Job, during stage: String) throws {
        guard job.testCrashDuringStage == stage else { return }
        // This hook is admitted only when the caller explicitly enables the
        // test environment. It gives the integration test a real abrupt exit.
        Foundation.exit(97)
    }
}

private struct Job {
    let vocabularyPath: String?
    let sourceURL: URL
    let runDirectory: URL
    let includeTurnEmbeddings: Bool
    let usesShortTurns: Bool
    let knownSpeakerCount: Int?
    let maximumSpeakerCount: Int?
    let testMode: Bool
    let testStageDelayMilliseconds: Int
    let testCrashDuringStage: String?

    init(payload: [String: JSONValue]) throws {
        guard let sourcePath = payload["sourcePath"]?.stringValue else { throw WorkerJobRunner.Error.missingValue("sourcePath") }
        guard let runPath = payload["runDirectory"]?.stringValue else { throw WorkerJobRunner.Error.missingValue("runDirectory") }
        guard sourcePath.hasPrefix("/"), runPath.hasPrefix("/") else { throw WorkerJobRunner.Error.invalidPath("sourcePath and runDirectory must be absolute local paths.") }
        includeTurnEmbeddings = payload["includeTurnEmbeddings"] == .boolean(true)
        usesShortTurns = payload["meetingAttributionPolicy"]?.stringValue == MeetingAttributionPolicy.profileID
        vocabularyPath = payload["vocabularyPath"]?.stringValue
        sourceURL = URL(fileURLWithPath: sourcePath)
        runDirectory = URL(fileURLWithPath: runPath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else { throw WorkerJobRunner.Error.invalidPath("Input audio does not exist at \(sourceURL.path).") }
        func count(_ key: String) throws -> Int? {
            guard let raw = payload[key] else { return nil }
            guard let value = raw.numberValue, value.isFinite, value > 0,
                  value < Double(Int.max), value.rounded() == value else { throw WorkerJobRunner.Error.invalidSpeakerCount }
            return Int(value)
        }
        knownSpeakerCount = try count("knownSpeakerCount")
        maximumSpeakerCount = try count("maximumSpeakerCount")
        guard knownSpeakerCount == nil || maximumSpeakerCount == nil else { throw WorkerJobRunner.Error.invalidSpeakerCount }
        testMode = payload["testMode"]?.boolValue == true
        testStageDelayMilliseconds = Int(payload["testStageDelayMilliseconds"]?.numberValue ?? 0)
        testCrashDuringStage = payload["testCrashDuringStage"]?.stringValue
        if testMode || testCrashDuringStage != nil {
            guard ProcessInfo.processInfo.environment["SCRIBE_TRANSCRIPTION_WORKER_TEST_MODE"] == "1" else { throw WorkerJobRunner.Error.unsafeTestMode }
        }
    }
}

private struct PreparedStage: Codable {
    let preparedAudioPath: String
    let sourceDurationSeconds: TimeInterval
    let sampleRate: Int
    let channels: Int
}

private struct DiarizationStage: Codable {
    let controlIntervals: [OfflineDiarizationAdapter.SpeakerInterval]?
    let voiceWindows: [SpeakerMarginWindow]?
    let intervals: [OfflineDiarizationAdapter.SpeakerInterval]
    let sourceDurationSeconds: TimeInterval
    let usedDiskBackedAudio: Bool
    let timings: OfflineDiarizationAdapter.Timings?
    let engine: OfflineDiarizationAdapter.Engine
    let configuration: OfflineDiarizationAdapter.AppliedConfiguration
    let clusteringDiagnostics: OfflineDiarizationAdapter.ClusteringDiagnostics
}

private struct Cancellation: LocalizedError {
    let afterStage: String
    var errorDescription: String? { "The request was cancelled at a stage boundary; completed stage outputs remain in the run directory." }
}

private enum PreparedAudio {
    static func prepare(source: URL, destination: URL) throws -> TimeInterval {
        let sourceFile = try AVAudioFile(forReading: source)
        let sourceFormat = sourceFile.processingFormat
        let duration = Double(sourceFile.length) / sourceFormat.sampleRate
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let input = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: 4_096),
              let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: 4_096),
              let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw WorkerJobRunner.Error.invalidPath("Could not create a 16 kHz mono audio conversion path.")
        }
        let temporary = destination.deletingLastPathComponent().appending(path: ".prepared-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            let output = try AVAudioFile(forWriting: temporary, settings: targetFormat.settings, commonFormat: .pcmFormatInt16, interleaved: true)
            var inputEnded = false
            var readError: Swift.Error?
            let sourceFrames = sourceFile.length
            while true {
                converted.frameLength = 0
                var conversionError: NSError?
                let status = converter.convert(to: converted, error: &conversionError) { requestedFrames, inputStatus in
                    let remaining = sourceFrames - sourceFile.framePosition
                    if !inputEnded, remaining > 0 {
                        do {
                            let count = min(Int64(requestedFrames), Int64(input.frameCapacity), remaining)
                            try sourceFile.read(into: input, frameCount: AVAudioFrameCount(count))
                            if input.frameLength > 0 {
                                inputStatus.pointee = .haveData
                                return input
                            }
                        } catch {
                            readError = error
                        }
                        inputEnded = true
                    }
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if let readError { throw readError }
                guard status != .error else {
                    throw conversionError ?? WorkerJobRunner.Error.invalidPath("Audio conversion failed.")
                }
                if converted.frameLength > 0 { try output.write(from: converted) }
                if status == .endOfStream { break }
            }
        }
        try AtomicReplaceFileWriter().publish(temporary, to: destination)
        return duration
    }
}

private extension JSONEncoder {
    static let workerCheckpoint: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
}
