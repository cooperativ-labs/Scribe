import SwiftUI

/// The two speaker hints in a recording's header: the maximum, then the
/// participants. Each is one button with its own popover, and each shortens
/// its label (words, then a number, then the icon alone) as room runs out.
/// The maximum works without a speaker library; participants need one.
struct MeetingSpeakerControls: View {
    let viewModel: TranscriptViewModel
    let file: TranscriptReviewFile
    let draftID: UUID
    var maxLabelWidth: CGFloat = 220

    var body: some View {
        HStack(spacing: 6) {
            MaximumSpeakersControl(viewModel: viewModel, draftID: draftID)
                .layoutPriority(1)
            if viewModel.canChooseParticipants(for: file) {
                MeetingParticipantPicker(viewModel: viewModel, draftID: draftID, maxLabelWidth: maxLabelWidth)
            }
        }
    }
}

/// What the maximum control says for a recording's hints.
struct MaximumSpeakersState: Equatable {
    enum Mode: Hashable { case automatic, upTo }

    enum Source: Equatable {
        case untouched
        case calendar
        case person
        /// "Exactly N" from Settings, which the person has not overridden.
        case settings
    }

    /// The number in force, or nil for Automatic.
    let count: Int?
    let source: Source

    init(hints: MeetingSpeakerHints?) {
        if let hints, hints.maximumOrigin != .person, let exact = hints.exactCountFromSettings {
            count = exact
            source = .settings
            return
        }
        count = hints?.maximumSpeakers
        source = switch hints?.maximumOrigin ?? .untouched {
        case .untouched: .untouched
        case .calendar: .calendar
        case .person: .person
        }
    }

    /// The radio choice shown; neither while Settings asks for an exact count.
    var mode: Mode? {
        if source == .settings { return nil }
        return count == nil ? .automatic : .upTo
    }

    var title: String {
        guard let count else { return "Automatic" }
        return source == .settings ? "Exactly \(count)" : "Up to \(count)"
    }

    var shortTitle: String { count.map(String.init) ?? "Auto" }

    var note: String {
        switch source {
        case .untouched where count == nil: "Scribe decides how many voices it hears."
        case .calendar where count != nil: "From the calendar invitation: \(count ?? 0) people."
        case .settings: "From Settings. Choose a value here to change this recording only."
        default: "Set for this recording."
        }
    }

    /// Why a count below the number of people listed matters. Listing more
    /// people than may speak is allowed, so this explains and never blocks.
    func lowCountWarning(listed: Int) -> String? {
        guard let count, listed > count else { return nil }
        let more = count == 1 ? "more than one person speaks" : "more than \(count) speak"
        return "You listed \(listed) people. If \(more), Scribe will merge some voices."
    }

    /// A typed maximum, or nil when it is not a whole number in range.
    static func parse(_ text: String) -> Int? {
        Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { MeetingSpeakerHints.supportedMaximum.contains($0) ? $0 : nil }
    }

    static let invalidMessage =
        "Enter a number from \(MeetingSpeakerHints.supportedMaximum.lowerBound) to \(MeetingSpeakerHints.supportedMaximum.upperBound)."
}

/// Says something to VoiceOver without moving focus or cutting off what it is
/// already saying.
@MainActor
func announcePolitely(_ text: String) {
    var message = AttributedString(text)
    message.accessibilitySpeechAnnouncementPriority = .low
    AccessibilityNotification.Announcement(message).post()
}

private struct MaximumSpeakersControl: View {
    let viewModel: TranscriptViewModel
    let draftID: UUID
    @State private var isOpen = false

    var body: some View {
        let state = MaximumSpeakersState(hints: viewModel.speakerHints(draftID: draftID))
        let warning = state.lowCountWarning(listed: viewModel.participants(draftID: draftID).count)
        Button {
            isOpen.toggle()
        } label: {
            ViewThatFits(in: .horizontal) {
                label(state.title)
                label(state.shortTitle)
                Image(systemName: "person.wave.2")
            }
        }
        .buttonStyle(.bordered)
        .help(warning ?? "Maximum speakers: \(state.title). \(state.note)")
        .accessibilityLabel("Maximum speakers")
        .accessibilityValue(state.title)
        .accessibilityHint(warning ?? "")
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            MaximumSpeakersPopover(viewModel: viewModel, draftID: draftID)
        }
    }

    private func label(_ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "person.wave.2")
            Text(text)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
        }
    }
}

struct MaximumSpeakersPopover: View {
    let viewModel: TranscriptViewModel
    let draftID: UUID
    /// What is being typed; nil while the field follows the recording, so a
    /// calendar default can still arrive in it.
    @State private var typed: String?
    @State private var isInvalid = false
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        let state = MaximumSpeakersState(hints: viewModel.speakerHints(draftID: draftID))
        let warning = state.lowCountWarning(listed: viewModel.participants(draftID: draftID).count)
        // While Automatic or Exactly, the number "Up to" would start at.
        let number = state.mode == .upTo ? state.count ?? 1 : viewModel.startingMaximum(draftID: draftID)
        VStack(alignment: .leading, spacing: 8) {
            Text("Maximum speakers")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            HStack(alignment: .lastTextBaseline, spacing: 6) {
                Picker("Maximum speakers", selection: mode(state)) {
                    Text("Automatic").tag(MaximumSpeakersState.Mode?.some(.automatic))
                    Text("Up to").tag(MaximumSpeakersState.Mode?.some(.upTo))
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                .fixedSize()
                TextField("Number", text: field(number))
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 44)
                    .focused($isFieldFocused)
                    .onSubmit(commit)
                    .disabled(state.mode != .upTo)
                    .accessibilityLabel("Maximum number of speakers")
                Stepper("Maximum speakers", value: stepper(number), in: MeetingSpeakerHints.supportedMaximum)
                    .labelsHidden()
                    .disabled(state.mode != .upTo)
                    .accessibilityValue("\(number)")
            }
            if isInvalid {
                caption(MaximumSpeakersState.invalidMessage, symbol: "exclamationmark.circle")
            }
            caption("Count everyone who might speak, including you.")
            caption(state.note)
            if let warning {
                caption(warning, symbol: "exclamationmark.triangle")
            }
        }
        .padding(12)
        .frame(width: 260, alignment: .leading)
        .onChange(of: isFieldFocused) { _, focused in
            if !focused { commit() }
        }
        .onDisappear(perform: commit)
        .onChange(of: state) { old, new in
            guard new.source == .calendar, old.source != .calendar else { return }
            announcePolitely("Maximum speakers set from the calendar: \(new.title).")
        }
    }

    @ViewBuilder
    private func caption(_ text: String, symbol: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if let symbol {
                Image(systemName: symbol).accessibilityHidden(true)
            }
            Text(text)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .foregroundStyle(symbol == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
    }

    private func mode(_ state: MaximumSpeakersState) -> Binding<MaximumSpeakersState.Mode?> {
        Binding(
            get: { state.mode },
            set: { chosen in
                guard let chosen else { return }
                typed = nil
                isInvalid = false
                viewModel.setMaximumSpeakers(
                    chosen == .automatic ? nil : viewModel.startingMaximum(draftID: draftID),
                    draftID: draftID
                )
            }
        )
    }

    private func field(_ number: Int) -> Binding<String> {
        Binding(
            get: { typed ?? String(number) },
            // The field writes back what it shows when it gains focus; only
            // a real change is the person's.
            set: { text in if typed != nil || text != String(number) { typed = text } }
        )
    }

    private func stepper(_ number: Int) -> Binding<Int> {
        Binding(
            get: { typed.flatMap(MaximumSpeakersState.parse) ?? number },
            set: { value in
                typed = nil
                isInvalid = false
                viewModel.setMaximumSpeakers(value, draftID: draftID)
            }
        )
    }

    /// Keeps a typed number. Anything else restores the last value and says why.
    private func commit() {
        guard let text = typed else { return }
        typed = nil
        let value = MaximumSpeakersState.parse(text)
        isInvalid = value == nil
        if let value {
            viewModel.setMaximumSpeakers(value, draftID: draftID)
        } else {
            announcePolitely(MaximumSpeakersState.invalidMessage)
        }
    }
}
