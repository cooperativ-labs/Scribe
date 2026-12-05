import Foundation
import Speakers

/// The people a recording's header says are in the meeting. Kept in the
/// meeting's draft and handed to its transcription run as an attribution
/// hint; choosing nobody leaves attribution as it always was.
extension TranscriptViewModel {
    /// The header offers the picker only while this meeting records, and
    /// only where the choice can be kept and people can be listed.
    func canChooseParticipants(for file: TranscriptReviewFile) -> Bool {
        file.isRecording && file.draft != nil && draftEditor != nil && directory != nil
    }

    /// Re-reads who can be chosen. Called when the picker appears and opens,
    /// so a voice saved during the meeting shows up.
    func loadParticipantCandidates() async {
        guard let directory else { return }
        do {
            let people = try await directory.voiceMatchablePeople()
            let sorted = people.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            if sorted != participantCandidates { participantCandidates = sorted }
        } catch {
            speakerActionMessage = TranscriptSpeakerActionMessage(
                text: "Could not read the speaker library: \(error.localizedDescription)",
                isFailure: true
            )
        }
    }

    func participantProfileIDs(draftID: UUID) -> [UUID] {
        _ = participantRevision
        return draftEditor?.participantProfileIDs(draftID: draftID) ?? []
    }

    /// The chosen people, in the order they were added. An ID the library no
    /// longer names is left out of the list but kept in the draft; the run
    /// treats a hint it cannot resolve as no hint.
    func participants(draftID: UUID) -> [SpeakerPersonRef] {
        let known = Dictionary(
            (people + participantCandidates).map { ($0.profileID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return participantProfileIDs(draftID: draftID).compactMap { known[$0] }
    }

    func setParticipant(_ person: SpeakerPersonRef, isSelected: Bool, draftID: UUID) {
        guard let draftEditor else { return }
        var ids = participantProfileIDs(draftID: draftID)
        if isSelected {
            guard !ids.contains(person.profileID) else { return }
            ids.append(person.profileID)
        } else {
            guard ids.contains(person.profileID) else { return }
            ids.removeAll { $0 == person.profileID }
        }
        draftEditor.setParticipantProfileIDs(draftID: draftID, ids)
        participantRevision &+= 1
    }
}
