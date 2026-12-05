import Foundation

/// Newline-delimited JSON envelope exchanged by the app and its bundled
/// transcription worker. Versions identify the batch and dictation contracts.
public struct WorkerEnvelope: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public static let dictationVersion = 2

    public enum Kind: String, Codable, Sendable {
        case request
        case progress
        case stageResult = "stage_result"
        case error
        case cancel
    }

    public let version: Int
    public let kind: Kind
    public let requestID: String
    public let payload: JSONValue

    public init(version: Int = WorkerEnvelope.currentVersion, kind: Kind, requestID: String, payload: JSONValue) {
        self.version = version
        self.kind = kind
        self.requestID = requestID
        self.payload = payload
    }
}

/// Framing and the record-size bound shared with the worker.
public enum WorkerWireFormat {
    /// One record is one UTF-8 JSON value terminated by a single LF. Results
    /// larger than this are written to the run directory by the worker and
    /// referenced by file name, so the control plane stays small in both
    /// directions.
    public static let maximumMessageBytes = 1_048_576
    public static let recordSeparator: UInt8 = 0x0A

    public static func decode(_ data: Data) throws -> WorkerEnvelope {
        guard data.count <= maximumMessageBytes else {
            throw WorkerWireFormatError.messageTooLarge(actualBytes: data.count, limitBytes: maximumMessageBytes)
        }
        let envelope: WorkerEnvelope
        do { envelope = try JSONDecoder().decode(WorkerEnvelope.self, from: data) }
        catch { throw WorkerWireFormatError.malformedMessage(error.localizedDescription) }
        guard envelope.version == WorkerEnvelope.currentVersion || envelope.version == WorkerEnvelope.dictationVersion else {
            throw WorkerWireFormatError.unsupportedVersion(envelope.version)
        }
        return envelope
    }

    /// Returns the record with its trailing separator, ready to write.
    public static func encode(_ envelope: WorkerEnvelope) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(envelope)
        guard data.count <= maximumMessageBytes else {
            throw WorkerWireFormatError.messageTooLarge(actualBytes: data.count, limitBytes: maximumMessageBytes)
        }
        data.append(recordSeparator)
        return data
    }
}

public enum WorkerWireFormatError: Error, Equatable, Sendable {
    case messageTooLarge(actualBytes: Int, limitBytes: Int)
    case unsupportedVersion(Int)
    case malformedMessage(String)
}

extension WorkerWireFormatError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .messageTooLarge(actualBytes, limitBytes):
            "A worker message of \(actualBytes) bytes exceeds the \(limitBytes)-byte protocol limit."
        case let .unsupportedVersion(version):
            "The worker speaks protocol version \(version); this build supports protocol versions \(WorkerEnvelope.currentVersion) (batch) and \(WorkerEnvelope.dictationVersion) (dictation)."
        case let .malformedMessage(reason):
            "The worker sent a malformed JSON record: \(reason)"
        }
    }
}
