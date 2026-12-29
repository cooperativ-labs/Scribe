import Foundation

/// The portable JSON format is independent of the SQLite and transcript formats.
struct SpeakerProfileArchive: Codable {
    static let formatIdentifier = "com.scribe.speaker-profiles"
    static let currentVersion = 1
    static let maximumFileSize = 64 * 1024 * 1024

    var format = Self.formatIdentifier
    var version = Self.currentVersion
    let profiles: [Profile]

    struct Profile: Codable {
        let profileID: UUID
        let displayName: String
        let automaticMatchingEnabled: Bool
        let createdAt: Date
        let updatedAt: Date
        let emailAddresses: [String]
        let signatures: [Signature]

        init(profile: SpeakerProfile, emailAddresses: [String]) {
            profileID = profile.profileID
            displayName = profile.displayName
            automaticMatchingEnabled = profile.automaticMatchingEnabled
            createdAt = profile.createdAt
            updatedAt = profile.updatedAt
            self.emailAddresses = emailAddresses
            signatures = profile.signatures.map(Signature.init)
        }
    }

    struct Signature: Codable {
        let signatureID: UUID
        let embeddingVector: [Float]
        let embeddingModel: SpeakerEmbeddingModelIdentity
        let preprocessingVersion: String
        let normalizationVersion: String
        let transformVersion: String
        let usableSpeechDuration: TimeInterval
        let qualityIndicators: SpeakerSignatureQuality
        let enrollmentSourceID: String
        let selectedTimeRanges: [SpeakerTimeRange]
        let confirmedAt: Date

        init(_ signature: SpeakerSignature) {
            signatureID = signature.signatureID
            embeddingVector = signature.embeddingVector
            embeddingModel = signature.embeddingModel
            preprocessingVersion = signature.preprocessingVersion
            normalizationVersion = signature.normalizationVersion
            transformVersion = signature.transformVersion
            usableSpeechDuration = signature.usableSpeechDuration
            qualityIndicators = signature.qualityIndicators
            enrollmentSourceID = signature.enrollmentSourceID
            selectedTimeRanges = signature.selectedTimeRanges
            confirmedAt = signature.confirmedAt
        }

        var draft: SpeakerSignatureDraft {
            SpeakerSignatureDraft(
                embeddingVector: embeddingVector,
                embeddingModel: embeddingModel,
                preprocessingVersion: preprocessingVersion,
                normalizationVersion: normalizationVersion,
                transformVersion: transformVersion,
                usableSpeechDuration: usableSpeechDuration,
                qualityIndicators: qualityIndicators,
                enrollmentSourceID: enrollmentSourceID,
                selectedTimeRanges: selectedTimeRanges,
                confirmedAt: confirmedAt,
                signatureID: signatureID
            )
        }

        func validate() throws {
            let metadata = [
                embeddingModel.modelID, embeddingModel.revision, preprocessingVersion,
                normalizationVersion, transformVersion, enrollmentSourceID,
            ]
            guard metadata.allSatisfy({ !$0.utf8.contains(0) }),
                  embeddingVector.contains(where: { $0 != 0 }), embeddingVector.allSatisfy(\.isFinite),
                  usableSpeechDuration.isFinite, usableSpeechDuration >= 0,
                  usableSpeechDuration.rounded() < Double(Int.max),
                  confirmedAt.timeIntervalSince1970.isFinite,
                  selectedTimeRanges.allSatisfy({ $0.startMs >= 0 && $0.endMs > $0.startMs })
            else { throw SpeakerProfileArchiveError.invalidSignature }
        }
    }

    private struct Header: Decodable {
        let format: String
        let version: Int
    }

    static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data),
              header.format == formatIdentifier
        else { throw SpeakerProfileArchiveError.invalidFile }
        guard header.version == currentVersion else {
            throw SpeakerProfileArchiveError.unsupportedVersion(header.version)
        }
        guard let archive = try? decoder.decode(Self.self, from: data) else {
            throw SpeakerProfileArchiveError.invalidFile
        }
        return archive
    }
}

public struct SpeakerProfileImportResult: Sendable, Equatable {
    public let importedCount: Int
    public let skippedCount: Int
}

enum SpeakerProfileArchiveError: LocalizedError {
    case invalidFile
    case unsupportedVersion(Int)
    case fileTooLarge
    case duplicateIdentifier
    case invalidProfile
    case invalidSignature

    var errorDescription: String? {
        switch self {
        case .invalidFile: "Choose a valid Scribe speaker profiles file."
        case let .unsupportedVersion(version): "This version of Scribe does not support speaker profiles file version \(version)."
        case .fileTooLarge: "The speaker profiles file exceeds 64 MB."
        case .duplicateIdentifier: "The file contains duplicate profile or voice signature identifiers."
        case .invalidProfile: "A profile in the file has invalid details or duplicate email addresses."
        case .invalidSignature: "A voice signature in the file has invalid data."
        }
    }
}
