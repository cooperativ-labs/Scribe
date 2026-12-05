import Foundation

/// A new profile changes the import fingerprint and keeps earlier runs replayable.
public enum MeetingAttributionPolicy {
    public static let profileID = "parakeet-v3-short-turn-voice-v1"
    public static let legacyProfileID = "parakeet-v3-offline-diarization-v2"
    public static func selectedProfile(legacy: String = legacyProfileID) -> String {
        UserDefaults.standard.bool(forKey: "ScribeUseLegacyMeetingPipeline") ? legacy : profileID
    }
    public static let outputFloorSeconds = 0.75
    public static let minimumVoiceMargin = 0.20
}

/// Per-track cosine advantages only. This record carries no acoustic vectors.
public struct SpeakerMarginWindow: Codable, Sendable {
    public let startSeconds: Double
    public let endSeconds: Double
    public let margins: [String: Double]

    public init(startSeconds: Double, endSeconds: Double, margins: [String: Double]) {
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.margins = margins
    }
}

/// Private acoustic evidence in the embedding checkpoint. The interval index
/// refers to the same worker run's primary (nonexclusive) diarization.
public struct SpeakerTurnEmbedding: Codable, Sendable, Equatable {
    public let intervalIndex: Int
    public let startSeconds: Double
    public let endSeconds: Double
    public let vector: [Float]

    public init(intervalIndex: Int, startSeconds: Double, endSeconds: Double, vector: [Float]) {
        self.intervalIndex = intervalIndex
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.vector = vector
    }
}
