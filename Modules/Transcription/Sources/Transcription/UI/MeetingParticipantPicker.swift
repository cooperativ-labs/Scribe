import ScribeDesign
import Speakers
import SwiftUI

/// Who is in the meeting being recorded. The button names the people chosen;
/// it opens a checklist of everyone whose saved voice the matcher can use,
/// where people are added and removed. One line tall at any width, so the
/// header around it never grows.
struct MeetingParticipantPicker: View {
    let viewModel: TranscriptViewModel
    let draftID: UUID
    /// Caps the label so long names truncate instead of pushing the
    /// recording controls out of the header.
    var maxLabelWidth: CGFloat = 220
    @State private var isOpen = false

    var body: some View {
        let chosen = viewModel.participants(draftID: draftID)
        Button {
            isOpen.toggle()
        } label: {
            Label {
                // The count of further people never truncates; long names do.
                HStack(spacing: 4) {
                    Text(Self.names(of: chosen))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let more = Self.overflow(of: chosen) {
                        Text(more)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
            } icon: {
                Image(systemName: chosen.isEmpty ? "person.badge.plus" : "person.2.fill")
            }
            .frame(maxWidth: maxLabelWidth)
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.bordered)
        .disabled(viewModel.participantCandidates.isEmpty && chosen.isEmpty)
        .help(chosen.isEmpty ? "Participants" : chosen.map(\.displayName).joined(separator: ", "))
        .accessibilityLabel("Participants")
        .accessibilityValue(chosen.isEmpty ? "None" : chosen.map(\.displayName).joined(separator: ", "))
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            MeetingParticipantChecklist(viewModel: viewModel, draftID: draftID)
        }
        .task { await viewModel.loadParticipantCandidates() }
        .onChange(of: isOpen) { _, open in
            if open { Task { await viewModel.loadParticipantCandidates() } }
        }
    }

    /// "Participants" for nobody; one or two names; else the first two and
    /// how many more.
    static func summary(of chosen: [SpeakerPersonRef]) -> String {
        [names(of: chosen), overflow(of: chosen)].compactMap { $0 }.joined(separator: " ")
    }

    static func names(of chosen: [SpeakerPersonRef]) -> String {
        chosen.isEmpty ? "Participants" : chosen.prefix(2).map(\.displayName).joined(separator: ", ")
    }

    static func overflow(of chosen: [SpeakerPersonRef]) -> String? {
        chosen.count > 2 ? "+\(chosen.count - 2)" : nil
    }
}

/// A checkbox per person. Someone chosen earlier who can no longer be
/// matched stays listed while chosen, so they can still be removed.
private struct MeetingParticipantChecklist: View {
    let viewModel: TranscriptViewModel
    let draftID: UUID

    var body: some View {
        let chosen = viewModel.participants(draftID: draftID)
        let chosenIDs = Set(chosen.map(\.profileID))
        let listed = MeetingParticipantPicker.listed(candidates: viewModel.participantCandidates, chosen: chosen)
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(listed) { person in
                    Toggle(isOn: Binding(
                        get: { chosenIDs.contains(person.profileID) },
                        set: { viewModel.setParticipant(person, isSelected: $0, draftID: draftID) }
                    )) {
                        Text(person.displayName)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .toggleStyle(.checkbox)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 240)
        .frame(maxHeight: 320)
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension MeetingParticipantPicker {
    /// Everyone who can be chosen, then anyone chosen who no longer can.
    static func listed(candidates: [SpeakerPersonRef], chosen: [SpeakerPersonRef]) -> [SpeakerPersonRef] {
        let candidateIDs = Set(candidates.map(\.profileID))
        return candidates + chosen.filter { !candidateIDs.contains($0.profileID) }
    }
}
