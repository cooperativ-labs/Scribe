import CryptoKit
import Foundation

/// The contract implemented by `ProcessingQueue` and consumed by local jobs such
/// as transcription. Capture always has priority over background work.
public protocol ProcessingScheduler: Sendable {
    /// Reports whether a recording is currently active.
    func isCaptureActive() async -> Bool

    /// Requests that a background job be deferred until recording permits it.
    func requestDeferral(for job: ProcessingJobDescriptor) async -> ProcessingJobDeferral

    /// Delivers suspension and resumption requests. Jobs act only at safe boundaries.
    func jobControlSignals(for jobID: UUID) async -> AsyncStream<ProcessingJobControlSignal>
}

public struct ProcessingJobDescriptor: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let kind: String

    public init(id: UUID = UUID(), kind: String) {
        self.id = id
        self.kind = kind
    }
}

public enum ProcessingJobDeferral: String, Codable, Sendable, Equatable {
    case startNow
    case deferUntilCaptureEnds
}

public enum ProcessingJobControlSignal: String, Codable, Sendable, Equatable {
    case suspend
    case resume
}

// MARK: - Transcription producer handoff

public struct TranscriptionRequest: Codable, Sendable, Equatable, Identifiable {
    public let requestID: UUID
    public let sourceURL: URL
    public let languageMode: TranscriptionLanguageMode
    public let expectedLanguage: String?
    public let speakerCount: TranscriptionSpeakerCount
    public let speakerMatching: TranscriptionSpeakerMatching
    /// Missing in historical requests means disabled.
    public let microphoneSpeakerPrior: Bool?
    public let recorderSessionDirectory: URL?
    public let speakerLibraryRevision: String?
    /// The content hash of the custom vocabulary in force when the request was
    /// made. Part of the run's configuration, so editing a glossary makes a
    /// rerun a genuinely new run rather than a repeat of the stored one.
    public let vocabularyRevision: String?
    public let modelProfileID: String
    /// Redirects TXT/JSON/SRT exports only; canonical data stays in the transcript store.
    public let exportDirectory: URL?
    public let provenance: TranscriptionProvenance?
    /// The name the transcript should open under, typically the calendar
    /// meeting the recording was made during. `nil` leaves the transcript named
    /// after its source file until a person renames it.
    public let title: String?
    /// The meeting draft a recorder session opened when capture started. It
    /// travels into the job record, so the link from a placeholder row to its
    /// run survives an outbox claim followed by a crash. Absent for imports and
    /// for every request written before drafts existed.
    public let draftID: UUID?
    /// Speaker-library profile IDs the person said were in the meeting, as
    /// chosen while it was recorded. A hint for speaker attribution only:
    /// unlisted people can still be recognised. Nil when none were chosen,
    /// which leaves attribution exactly as it was before hints existed.
    public let participantProfileIDs: [UUID]?
    /// Where `speakerCount` came from when it was chosen for this meeting, so
    /// a later rerun keeps it. Nil when Settings supplied it, as in every
    /// request from before this existed. Not part of the import fingerprint:
    /// it does not change the transcript.
    public let speakerCountSource: TranscriptionSpeakerCountSource?

    public var id: UUID { requestID }

    public init(
        requestID: UUID = UUID(),
        sourceURL: URL,
        languageMode: TranscriptionLanguageMode = .automatic,
        expectedLanguage: String? = nil,
        speakerCount: TranscriptionSpeakerCount = .automatic,
        speakerMatching: TranscriptionSpeakerMatching = .enabled,
        microphoneSpeakerPrior: Bool = false,
        recorderSessionDirectory: URL? = nil,
        speakerLibraryRevision: String? = nil,
        vocabularyRevision: String? = nil,
        modelProfileID: String,
        exportDirectory: URL? = nil,
        provenance: TranscriptionProvenance? = nil,
        title: String? = nil,
        draftID: UUID? = nil,
        participantProfileIDs: [UUID]? = nil,
        speakerCountSource: TranscriptionSpeakerCountSource? = nil
    ) {
        self.requestID = requestID
        self.sourceURL = sourceURL
        self.languageMode = languageMode
        self.expectedLanguage = expectedLanguage
        self.speakerCount = speakerCount
        self.speakerMatching = speakerMatching
        self.microphoneSpeakerPrior = microphoneSpeakerPrior ? true : nil
        self.recorderSessionDirectory = recorderSessionDirectory
        self.speakerLibraryRevision = speakerLibraryRevision
        self.vocabularyRevision = vocabularyRevision
        self.modelProfileID = modelProfileID
        self.exportDirectory = exportDirectory
        self.provenance = provenance
        self.title = title
        self.draftID = draftID
        self.participantProfileIDs = Self.normalizedParticipants(participantProfileIDs)
        self.speakerCountSource = speakerCountSource
    }

    /// Distinct IDs in the order chosen, or nil for none, so an empty choice
    /// encodes exactly like a request written before participants existed.
    public static func normalizedParticipants(_ ids: [UUID]?) -> [UUID]? {
        var seen = Set<UUID>()
        let distinct = (ids ?? []).filter { seen.insert($0).inserted }
        return distinct.isEmpty ? nil : distinct
    }

    /// The request ID the recorder uses for a session's final handoff.
    ///
    /// Deterministic (a name-based UUID of the session ID), so a request
    /// published twice for one recording — after a crash, or by launch
    /// reconciliation — is recognisable as the same request and never
    /// allocates a second transcription run.
    public static func recorderRequestID(forSession sessionID: UUID) -> UUID {
        NameBasedUUID.make(namespace: recorderRequestNamespace, name: sessionID.uuidString.lowercased())
    }

    /// A fixed namespace for `recorderRequestID(forSession:)`. Changing it would
    /// stop old outbox files from deduplicating against new ones.
    static let recorderRequestNamespace = UUID(uuidString: "6F2C5A44-0B8E-4C55-9C1E-7A0D3E5B9F21")!
}

/// RFC 4122 version 5 (SHA-1, name-based) UUIDs.
public enum NameBasedUUID {
    public static func make(namespace: UUID, name: String) -> UUID {
        var bytes = withUnsafeBytes(of: namespace.uuid) { Array($0) }
        bytes.append(contentsOf: Array(name.utf8))
        var digest = Array(Insecure.SHA1.hash(data: bytes)).prefix(16).map { $0 }
        digest[6] = (digest[6] & 0x0F) | 0x50
        digest[8] = (digest[8] & 0x3F) | 0x80
        return UUID(uuid: (
            digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]
        ))
    }
}

public enum TranscriptionLanguageMode: String, Codable, Sendable, Equatable {
    case automatic
}

public enum TranscriptionSpeakerCountSource: String, Codable, Sendable, Equatable {
    /// Set for the recording, by the person or its calendar invitation.
    case recording
    /// Chosen when reprocessing the meeting.
    case rerun
}

public enum TranscriptionSpeakerCount: Sendable, Equatable {
    public static let recordingMaximumLimit = 50

    case automatic
    case known(Int)
    case upTo(Int)

    /// The count as it reads inside a sentence, such as "up to 4 speakers".
    public var phrase: String {
        switch self {
        case .automatic: "automatic speaker count"
        case .known(let count): "exactly \(count) speaker\(count == 1 ? "" : "s")"
        case .upTo(let count): "up to \(count) speaker\(count == 1 ? "" : "s")"
        }
    }
}

extension TranscriptionSpeakerCount: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let count = try? container.decode(Int.self) {
            self = .known(count)
        } else if let bounds = try? container.decode([String: Int].self), let maximum = bounds["upTo"], maximum > 0 {
            self = .upTo(maximum)
        } else if try container.decode(String.self) == "automatic" {
            self = .automatic
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "speakerCount must be automatic or a known count")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .automatic: try container.encode("automatic")
        case .known(let count): try container.encode(count)
        case .upTo(let count): try container.encode(["upTo": count])
        }
    }
}

public enum TranscriptionSpeakerMatching: String, Codable, Sendable, Equatable {
    case enabled
    case disabled
}

/// Paths shared by capture, processing, and transcription for managed recordings.
public enum RecorderMeetingDirectory {
    public static let sourceFileName = "source.m4a"
    public static let captureDirectoryName = "capture"
    private static let diagnosticTrackFileNames = ["system.flac", "microphone.flac"]

    public static func removeCaptureAudio(in directory: URL, fileManager: FileManager = .default) throws {
        for name in [captureDirectoryName] + diagnosticTrackFileNames {
            let item = directory.appendingPathComponent(name)
            if fileManager.fileExists(atPath: item.path) {
                try fileManager.removeItem(at: item)
            }
        }
    }

    public static func name(for sessionID: UUID) -> String {
        "meeting--recorder-\(sessionID.uuidString.lowercased())"
    }

    public static func contains(_ directory: URL, sessionID: UUID, in library: URL) -> Bool {
        let resolved = directory.resolvingSymlinksInPath().standardizedFileURL
        return resolved.lastPathComponent == name(for: sessionID)
            && resolved.deletingLastPathComponent().path == library.resolvingSymlinksInPath().standardizedFileURL.path
    }
}

public struct TranscriptionProvenance: Codable, Sendable, Equatable {
    public static let recorderProducerID = "com.scribe.recorder"

    public let producerID: String
    public let sessionID: UUID

    public init(producerID: String, sessionID: UUID) {
        self.producerID = producerID
        self.sessionID = sessionID
    }
}

/// The durable handoff point a producer writes finished recordings into, as a
/// consumer sees it.
///
/// The submitting half lives with the recorder's storage; this half is declared
/// here, with the rest of the producer-handoff contract, so neither module has
/// to depend on the other to be built, shipped, or tested.
public protocol TranscriptionHandoffSource: Sendable {
    func pendingRequests() async throws -> [TranscriptionRequest]
    /// Called only once a consumer has taken durable responsibility for a request.
    func claim(_ requestID: UUID) async throws
}

public struct TranscriptionEvent: Codable, Sendable, Equatable {
    public let requestID: UUID
    public let stage: String
    public let progress: TranscriptionProgress?
    public let warning: TranscriptionDiagnostic?
    public let error: TranscriptionDiagnostic?

    public init(requestID: UUID, stage: String, progress: TranscriptionProgress? = nil, warning: TranscriptionDiagnostic? = nil, error: TranscriptionDiagnostic? = nil) {
        self.requestID = requestID
        self.stage = stage
        self.progress = progress
        self.warning = warning
        self.error = error
    }
}

public struct TranscriptionProgress: Codable, Sendable, Equatable {
    public let completedUnits: Int
    public let totalUnits: Int

    public init(completedUnits: Int, totalUnits: Int) {
        self.completedUnits = completedUnits
        self.totalUnits = totalUnits
    }
}

public struct TranscriptionDiagnostic: Codable, Sendable, Equatable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

// MARK: - Recorder session manifest

/// A versioned recorder-session `metadata.json` manifest.
///
/// Stable consumer fields are `schemaVersion`, `processing.state`, and
/// `tracks.final.checksum` (the checksum for the declared final file). New schema versions
/// must add fields rather than renaming or changing the meaning of those paths.
public struct RecorderSessionManifest: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    /// Stable consumer field: recognized schema version.
    public let schemaVersion: Int
    public let sessionID: UUID
    public let appBuild: String
    public let macOSVersion: String
    public let startedAt: Date
    public let endedAt: Date?
    public let durationSeconds: TimeInterval?
    public let completionStatus: RecorderSessionCompletionStatus
    public let capture: CaptureMetadata
    public let tracks: RecorderTrackCollection
    public let gaps: [CaptureGap]
    public let interruptions: [CaptureInterruption]
    public let processing: ProcessingMetadata
    /// The meeting this session recorded, when one was known at start: the
    /// calendar event's title. Additive and optional, so older manifests decode
    /// unchanged and older readers ignore it.
    public let title: String?

    public init(schemaVersion: Int = Self.currentSchemaVersion, sessionID: UUID, appBuild: String, macOSVersion: String, startedAt: Date, endedAt: Date? = nil, durationSeconds: TimeInterval? = nil, completionStatus: RecorderSessionCompletionStatus, capture: CaptureMetadata, tracks: RecorderTrackCollection, gaps: [CaptureGap] = [], interruptions: [CaptureInterruption] = [], processing: ProcessingMetadata, title: String? = nil) {
        self.schemaVersion = schemaVersion
        self.sessionID = sessionID
        self.appBuild = appBuild
        self.macOSVersion = macOSVersion
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.completionStatus = completionStatus
        self.capture = capture
        self.tracks = tracks
        self.gaps = gaps
        self.interruptions = interruptions
        self.processing = processing
        self.title = title
    }

    /// A copy with the given fields replaced. A field left out keeps its
    /// current value, so a field added to the manifest is carried by every
    /// rewrite rather than dropped by the ones that forgot it.
    public func replacing(
        endedAt: Date? = nil,
        durationSeconds: TimeInterval? = nil,
        completionStatus: RecorderSessionCompletionStatus? = nil,
        capture: CaptureMetadata? = nil,
        tracks: RecorderTrackCollection? = nil,
        interruptions: [CaptureInterruption]? = nil,
        processing: ProcessingMetadata? = nil
    ) -> RecorderSessionManifest {
        RecorderSessionManifest(
            schemaVersion: schemaVersion,
            sessionID: sessionID,
            appBuild: appBuild,
            macOSVersion: macOSVersion,
            startedAt: startedAt,
            endedAt: endedAt ?? self.endedAt,
            durationSeconds: durationSeconds ?? self.durationSeconds,
            completionStatus: completionStatus ?? self.completionStatus,
            capture: capture ?? self.capture,
            tracks: tracks ?? self.tracks,
            gaps: gaps,
            interruptions: interruptions ?? self.interruptions,
            processing: processing ?? self.processing,
            title: title
        )
    }
}

public enum RecorderSessionCompletionStatus: String, Codable, Sendable, Equatable {
    case complete
    case interrupted
    case failed
}

/// Capture lifecycle is deliberately independent from background processing.
public enum CaptureState: String, Codable, Sendable, Equatable {
    case capturing
    case complete
    case interrupted
}

/// Processing lifecycle is deliberately independent from capture lifecycle.
public enum ProcessingState: String, Codable, Sendable, Equatable {
    case pending
    case running
    case complete
    case failed
}

public struct CaptureMetadata: Codable, Sendable, Equatable {
    public let state: CaptureState
    public let scope: CaptureScope
    public let microphone: AudioDeviceIdentity
    public let outputDeviceChanges: [OutputDeviceChange]

    public init(state: CaptureState, scope: CaptureScope, microphone: AudioDeviceIdentity, outputDeviceChanges: [OutputDeviceChange] = []) {
        self.state = state
        self.scope = scope
        self.microphone = microphone
        self.outputDeviceChanges = outputDeviceChanges
    }

    /// A copy with the given fields replaced; the rest keep their values.
    public func replacing(
        state: CaptureState? = nil,
        scope: CaptureScope? = nil,
        microphone: AudioDeviceIdentity? = nil,
        outputDeviceChanges: [OutputDeviceChange]? = nil
    ) -> CaptureMetadata {
        CaptureMetadata(
            state: state ?? self.state,
            scope: scope ?? self.scope,
            microphone: microphone ?? self.microphone,
            outputDeviceChanges: outputDeviceChanges ?? self.outputDeviceChanges
        )
    }
}

public struct CaptureScope: Codable, Sendable, Equatable {
    public let applicationBundleIdentifiers: [String]
    public let processIdentifiers: [Int32]

    public init(applicationBundleIdentifiers: [String], processIdentifiers: [Int32]) {
        self.applicationBundleIdentifiers = applicationBundleIdentifiers
        self.processIdentifiers = processIdentifiers
    }
}

public struct AudioDeviceIdentity: Codable, Sendable, Equatable {
    public let uniqueID: String
    public let name: String

    public init(uniqueID: String, name: String) {
        self.uniqueID = uniqueID
        self.name = name
    }
}

public struct OutputDeviceChange: Codable, Sendable, Equatable {
    public let occurredAt: Date
    public let previousDevice: AudioDeviceIdentity?
    public let currentDevice: AudioDeviceIdentity

    public init(occurredAt: Date, previousDevice: AudioDeviceIdentity?, currentDevice: AudioDeviceIdentity) {
        self.occurredAt = occurredAt
        self.previousDevice = previousDevice
        self.currentDevice = currentDevice
    }
}

public struct RecorderTrackCollection: Codable, Sendable, Equatable {
    public let system: RecorderTrackManifest?
    public let microphone: RecorderTrackManifest?
    /// Stable consumer field: `tracks.final.checksum` is the verified final-file checksum.
    public let finalTrack: RecorderTrackManifest?

    enum CodingKeys: String, CodingKey { case system, microphone, finalTrack = "final" }

    public init(system: RecorderTrackManifest? = nil, microphone: RecorderTrackManifest? = nil, finalTrack: RecorderTrackManifest? = nil) {
        self.system = system
        self.microphone = microphone
        self.finalTrack = finalTrack
    }
}

public struct RecorderTrackManifest: Codable, Sendable, Equatable {
    public let sourceFormat: AudioSourceFormat
    public let firstMediaTimestampSeconds: TimeInterval
    public let frameCount: Int64
    public let fileName: String
    public let checksum: String
    public let journalReference: String?

    public init(sourceFormat: AudioSourceFormat, firstMediaTimestampSeconds: TimeInterval, frameCount: Int64, fileName: String, checksum: String, journalReference: String? = nil) {
        self.sourceFormat = sourceFormat
        self.firstMediaTimestampSeconds = firstMediaTimestampSeconds
        self.frameCount = frameCount
        self.fileName = fileName
        self.checksum = checksum
        self.journalReference = journalReference
    }
}

public struct AudioSourceFormat: Codable, Sendable, Equatable {
    public let sampleRate: Double
    public let channelCount: Int
    public let formatDescription: String

    public init(sampleRate: Double, channelCount: Int, formatDescription: String) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.formatDescription = formatDescription
    }
}

public struct CaptureGap: Codable, Sendable, Equatable {
    public let track: RecorderTrackKind?
    public let startedAtSeconds: TimeInterval
    public let durationSeconds: TimeInterval
    public let reason: String

    public init(track: RecorderTrackKind? = nil, startedAtSeconds: TimeInterval, durationSeconds: TimeInterval, reason: String) {
        self.track = track
        self.startedAtSeconds = startedAtSeconds
        self.durationSeconds = durationSeconds
        self.reason = reason
    }
}

public enum RecorderTrackKind: String, Codable, Sendable, Equatable {
    case system
    case microphone
    case final
}

public struct CaptureInterruption: Codable, Sendable, Equatable {
    public let occurredAt: Date
    public let reason: String

    public init(occurredAt: Date, reason: String) {
        self.occurredAt = occurredAt
        self.reason = reason
    }
}

public struct ProcessingMetadata: Codable, Sendable, Equatable {
    /// Stable consumer field. A transcription importer accepts only `.complete`.
    public let state: ProcessingState
    public let dependencyVersions: [String: String]
    public let configuration: [String: JSONValue]
    public let resamplingCorrections: [ResamplingCorrection]
    public let delayCorrections: [DelayCorrection]
    public let mixGains: [String: Double]
    public let errors: [ManifestError]

    public init(state: ProcessingState, dependencyVersions: [String: String] = [:], configuration: [String: JSONValue] = [:], resamplingCorrections: [ResamplingCorrection] = [], delayCorrections: [DelayCorrection] = [], mixGains: [String: Double] = [:], errors: [ManifestError] = []) {
        self.state = state
        self.dependencyVersions = dependencyVersions
        self.configuration = configuration
        self.resamplingCorrections = resamplingCorrections
        self.delayCorrections = delayCorrections
        self.mixGains = mixGains
        self.errors = errors
    }
}

public struct ResamplingCorrection: Codable, Sendable, Equatable {
    public let track: RecorderTrackKind
    public let originalSampleRate: Double
    public let outputSampleRate: Double

    public init(track: RecorderTrackKind, originalSampleRate: Double, outputSampleRate: Double) {
        self.track = track
        self.originalSampleRate = originalSampleRate
        self.outputSampleRate = outputSampleRate
    }
}

public struct DelayCorrection: Codable, Sendable, Equatable {
    public let track: RecorderTrackKind
    public let delaySeconds: TimeInterval

    public init(track: RecorderTrackKind, delaySeconds: TimeInterval) {
        self.track = track
        self.delaySeconds = delaySeconds
    }
}

public struct ManifestError: Codable, Sendable, Equatable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

public enum RecorderSessionManifestCodec {
    public static func encode(_ manifest: RecorderSessionManifest) throws -> Data {
        let encoder = JSONEncoder.scribeManifest
        return try encoder.encode(manifest)
    }

    public static func decode(_ data: Data) throws -> RecorderSessionManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(RecorderSessionManifest.self, from: data)
    }
}

/// The bundled Draft 2020-12 JSON Schema for `metadata.json`.
enum RecorderSessionManifestSchema {
    public static var data: Data {
        guard let url = Bundle.module.url(forResource: "RecorderSessionManifest", withExtension: "schema.json"),
              let data = try? Data(contentsOf: url) else {
            preconditionFailure("RecorderSessionManifest.schema.json is missing from ScribeAppCore resources")
        }
        return data
    }
}

public enum AtomicReplaceFileWriterError: Error, Equatable {
    case destinationHasNoParentDirectory
}

/// Writes a completed manifest through a same-directory temporary file, then atomically replaces it.
public final class AtomicReplaceFileWriter: @unchecked Sendable {
    public typealias CommitOperation = @Sendable (_ temporaryURL: URL, _ destinationURL: URL) throws -> Void

    private let fileManager: FileManager
    private let commitOperation: CommitOperation?

    /// `commitOperation` exists to make failure behavior testable without weakening production replacement.
    public init(fileManager: FileManager = .default, commitOperation: CommitOperation? = nil) {
        self.fileManager = fileManager
        self.commitOperation = commitOperation
    }

    public func write(_ manifest: RecorderSessionManifest, to destinationURL: URL) throws {
        try write(RecorderSessionManifestCodec.encode(manifest), to: destinationURL)
    }

    public func write(_ data: Data, to destinationURL: URL) throws {
        let directoryURL = destinationURL.deletingLastPathComponent()
        guard !directoryURL.path.isEmpty else { throw AtomicReplaceFileWriterError.destinationHasNoParentDirectory }
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let temporaryURL = directoryURL.appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporaryURL, options: .withoutOverwriting)
        } catch {
            try? fileManager.removeItem(at: temporaryURL)
            throw error
        }
        try publish(temporaryURL, to: destinationURL)
    }

    /// Moves a file already staged beside `destinationURL` into place, replacing
    /// any existing file atomically. The staged file is removed on failure.
    public func publish(_ stagedURL: URL, to destinationURL: URL) throws {
        do {
            if let commitOperation {
                try commitOperation(stagedURL, destinationURL)
            } else if fileManager.fileExists(atPath: destinationURL.path) {
                _ = try fileManager.replaceItemAt(destinationURL, withItemAt: stagedURL)
            } else {
                try fileManager.moveItem(at: stagedURL, to: destinationURL)
            }
        } catch {
            try? fileManager.removeItem(at: stagedURL)
            throw error
        }
    }
}
