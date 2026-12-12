import Foundation
import Platform
import ScribeAppCore

/// Who last set a speaker hint. "Never touched" and "cleared on purpose" both
/// leave the value empty; only the origin tells them apart.
public enum MeetingHintOrigin: String, Codable, Sendable {
    case untouched
    case calendar
    case person
}

/// How many voices a recording may hold, and where that number and the
/// participant list came from. The participants themselves stay in
/// `MeetingDraft.participantProfileIDs`.
public struct MeetingSpeakerHints: Codable, Sendable, Equatable {
    public static let supportedMaximum = 1 ... TranscriptionSpeakerCount.recordingMaximumLimit

    /// Nil is Automatic.
    public fileprivate(set) var maximumSpeakers: Int?
    public fileprivate(set) var maximumOrigin: MeetingHintOrigin
    public fileprivate(set) var participantsOrigin: MeetingHintOrigin
    /// "Exactly N" in Settings when capture started, so changing Settings
    /// during a meeting does not change that meeting.
    public let exactCountFromSettings: Int?

    public init(
        maximumSpeakers: Int? = nil,
        maximumOrigin: MeetingHintOrigin = .untouched,
        participantsOrigin: MeetingHintOrigin = .untouched,
        exactCountFromSettings: Int? = nil
    ) {
        self.maximumSpeakers = maximumSpeakers.flatMap { Self.supportedMaximum.contains($0) ? $0 : nil }
        self.maximumOrigin = maximumOrigin
        self.participantsOrigin = participantsOrigin
        self.exactCountFromSettings = exactCountFromSettings.flatMap { $0 > 0 ? $0 : nil }
    }

    /// Never throws for a bad value: one would make the whole draft, notes
    /// included, unreadable. An origin this build does not know is treated as
    /// the person's, so nothing overwrites it.
    public init(from decoder: Decoder) throws {
        let values = try? decoder.container(keyedBy: CodingKeys.self)
        func decode<Value: Decodable>(_ key: CodingKeys) -> Value? { try? values?.decode(Value.self, forKey: key) }
        self.init(
            maximumSpeakers: decode(.maximumSpeakers),
            maximumOrigin: decode(.maximumOrigin) ?? .person,
            participantsOrigin: decode(.participantsOrigin) ?? .person,
            exactCountFromSettings: decode(.exactCountFromSettings)
        )
    }
}

/// Every change to the hints. Each is refused once the draft has left
/// `recording`; that phase change is what freezes them for transcription.
extension MeetingDraft {
    private var isRecording: Bool { phase == .recording }

    /// The person's maximum, or nil for Automatic. Choosing either marks the
    /// field as theirs, even when the value is the one already there.
    mutating func setMaximumSpeakers(_ maximum: Int?) {
        guard isRecording, maximum.map(MeetingSpeakerHints.supportedMaximum.contains) ?? true else { return }
        // A draft from before hints: people already listed were chosen by hand.
        var hints = speakerHints ?? MeetingSpeakerHints(participantsOrigin: participantProfileIDs == nil ? .untouched : .person)
        hints.maximumSpeakers = maximum
        hints.maximumOrigin = .person
        speakerHints = hints
    }

    /// The person's participants. Clearing the list counts as a choice. A
    /// draft from before hints keeps none, so its count still comes from
    /// Settings.
    mutating func setParticipants(_ profileIDs: [UUID]) {
        guard isRecording else { return }
        participantProfileIDs = TranscriptionRequest.normalizedParticipants(profileIDs)
        speakerHints?.participantsOrigin = .person
    }

    /// Fills each field nobody has touched. Runs once per recording.
    mutating func applyCalendarDefaults(_ defaults: MeetingCalendarDefaults) {
        guard isRecording, var hints = speakerHints else { return }
        if hints.maximumOrigin == .untouched, let maximum = defaults.maximumSpeakers,
           MeetingSpeakerHints.supportedMaximum.contains(maximum) {
            hints.maximumSpeakers = maximum
            hints.maximumOrigin = .calendar
        }
        if hints.participantsOrigin == .untouched,
           let participants = TranscriptionRequest.normalizedParticipants(defaults.participantProfileIDs) {
            participantProfileIDs = participants
            hints.participantsOrigin = .calendar
        }
        speakerHints = hints
    }

    /// The speaker count this recording is transcribed with, and whether the
    /// recording itself supplied it. A maximum the person set beats "Exactly N"
    /// in Settings, which beats the calendar. `currentSetting` is used only by
    /// drafts from before hints existed.
    public func resolvedSpeakerCount(
        currentSetting: TranscriptionSpeakerCount
    ) -> (count: TranscriptionSpeakerCount, source: TranscriptionSpeakerCountSource?) {
        guard let hints = speakerHints else { return (currentSetting, nil) }
        let maximum = hints.maximumSpeakers.map(TranscriptionSpeakerCount.upTo)
        if hints.maximumOrigin == .person { return (maximum ?? .automatic, .recording) }
        if let exact = hints.exactCountFromSettings { return (.known(exact), nil) }
        if let maximum { return (maximum, .recording) }
        return (.automatic, nil)
    }
}
