import ScribeDesign
import Speakers
import SwiftUI

/// Who is in the meeting being recorded. The button names the people chosen;
/// it opens a checklist of every saved profile, where people are added and
/// removed. One line tall at any width, so the header around it never grows.
struct MeetingParticipantPicker: View {
    let viewModel: TranscriptViewModel
    let draftID: UUID
    /// Caps the names so long ones truncate instead of pushing the recording
    /// controls out of the header.
    var maxLabelWidth: CGFloat = 220
    @State private var isOpen = false

    var body: some View {
        let chosen = viewModel.participants(draftID: draftID)
        let symbol = chosen.isEmpty ? "person.badge.plus" : "person.2.fill"
        let names = chosen.isEmpty ? "None" : chosen.map(\.displayName).joined(separator: ", ")
        Button {
            isOpen.toggle()
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    Image(systemName: symbol)
                    CappedWidth(maximum: maxLabelWidth) {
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
                    }
                }
                HStack(spacing: 4) {
                    Image(systemName: symbol)
                    if !chosen.isEmpty {
                        Text("\(chosen.count)")
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                Image(systemName: symbol)
            }
        }
        .buttonStyle(.bordered)
        .help(chosen.isEmpty ? "Participants" : names)
        .accessibilityLabel("Participants")
        .accessibilityValue(names)
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            MeetingParticipantChecklist(viewModel: viewModel, draftID: draftID)
        }
        // Again whenever the list changes, so a calendar default names people
        // saved since the header appeared.
        .task(id: viewModel.participantProfileIDs(draftID: draftID)) { await viewModel.loadParticipantCandidates() }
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

/// Gives its one child at most `maximum` points, without stretching a shorter
/// child to fill them.
private struct CappedWidth: Layout {
    let maximum: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = min(proposal.width ?? maximum, maximum)
        return subviews.first?.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// A checkbox per saved profile, saying why a person cannot be named
/// automatically where that is so.
struct MeetingParticipantChecklist: View {
    let viewModel: TranscriptViewModel
    let draftID: UUID
    /// Who was chosen when the list opened. They lead it, and ticking a box
    /// never moves a row from under the pointer or VoiceOver.
    @State private var leading: Set<UUID>?

    var body: some View {
        let chosen = viewModel.participants(draftID: draftID)
        let chosenIDs = Set(chosen.map(\.profileID))
        let warning = MaximumSpeakersState(hints: viewModel.speakerHints(draftID: draftID))
            .lowCountWarning(listed: chosen.count)
        VStack(alignment: .leading, spacing: 0) {
            if let candidates = viewModel.participantCandidates {
                if candidates.isEmpty {
                    Text("Add people in Speakers.")
                        .lineLimit(2)
                        .foregroundStyle(.secondary)
                        .padding(12)
                } else {
                    list(Self.listed(candidates, leading: leading ?? chosenIDs), chosenIDs: chosenIDs)
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .padding(12)
                    .accessibilityLabel("Reading saved people")
            }
            if let warning {
                Divider()
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(12)
            }
        }
        .frame(width: 260, alignment: .leading)
        .onAppear { leading = chosenIDs }
        .onChange(of: viewModel.speakerHints(draftID: draftID)?.participantsOrigin) { old, new in
            guard new == .calendar, old != .calendar else { return }
            let names = viewModel.participants(draftID: draftID).map(\.displayName).joined(separator: ", ")
            announcePolitely("Participants filled from the calendar: \(names).")
        }
    }

    private func list(_ listed: [TranscriptParticipantCandidate], chosenIDs: Set<UUID>) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(listed) { candidate in
                    Toggle(isOn: Binding(
                        get: { chosenIDs.contains(candidate.id) },
                        set: { viewModel.setParticipant(candidate.person, isSelected: $0, draftID: draftID) }
                    )) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(candidate.person.displayName)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if let reason = candidate.voice.label {
                                Text(reason)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 320)
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension MeetingParticipantChecklist {
    /// Chosen people, then those with a usable voice, then the rest; each
    /// group keeps the order it came in, which is by name.
    static func listed(_ candidates: [TranscriptParticipantCandidate], leading: Set<UUID>) -> [TranscriptParticipantCandidate] {
        let first = candidates.filter { leading.contains($0.id) }
        let others = candidates.filter { !leading.contains($0.id) }
        return first + others.filter { $0.voice == .usable } + others.filter { $0.voice != .usable }
    }
}
