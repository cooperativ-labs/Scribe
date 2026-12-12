import Foundation
import Speakers

/// The people a recording's header says are in the meeting. Kept in the
/// meeting's draft and handed to its transcription run as an attribution
/// hint; choosing nobody leaves attribution as it always was.
extension TranscriptViewModel {
    /// The header offers the speaker hints only while this meeting records
    /// and there is a draft to keep them in.
    func canEditSpeakerHints(for file: TranscriptReviewFile) -> Bool {
        file.isRecording && file.draft != nil && draftEditor != nil
    }

    /// Participants also need a library to list people from.
    func canChooseParticipants(for file: TranscriptReviewFile) -> Bool {
        canEditSpeakerHints(for: file) && directory != nil
    }

    func speakerHints(draftID: UUID) -> MeetingSpeakerHints? {
        _ = participantRevision
        return draftEditor?.speakerHints(draftID: draftID)
    }

    /// The person's maximum for this recording, or nil for Automatic.
    func setMaximumSpeakers(_ maximum: Int?, draftID: UUID) {
        guard let draftEditor else { return }
        if let value = maximum ?? speakerHints(draftID: draftID)?.maximumSpeakers {
            rememberedMaximums[draftID] = value
        }
        draftEditor.setMaximumSpeakers(draftID: draftID, maximum)
        participantRevision &+= 1
    }

    /// Where "Up to" starts: the number this recording had before, else
    /// room for everyone listed and never fewer than two.
    func startingMaximum(draftID: UUID) -> Int {
        speakerHints(draftID: draftID)?.maximumSpeakers
            ?? rememberedMaximums[draftID]
            ?? min(max(2, participants(draftID: draftID).count), MeetingSpeakerHints.supportedMaximum.upperBound)
    }

    /// Re-reads who can be chosen. Called when the picker appears and opens,
    /// so a voice saved during the meeting shows up.
    func loadParticipantCandidates() async {
        guard let directory else { return }
        do {
            let candidates = try await directory.participantCandidates()
            let sorted = candidates.sorted {
                $0.person.displayName.localizedStandardCompare($1.person.displayName) == .orderedAscending
            }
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
        // Once read, the candidates are the whole library; `people` may still
        // hold someone deleted since the window opened.
        let known = Dictionary(
            (participantCandidates?.map(\.person) ?? people).map { ($0.profileID, $0) },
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
