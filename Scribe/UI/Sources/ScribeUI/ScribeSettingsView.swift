import AppKit
import Platform
import SwiftUI
import Vocabulary

/// The compact settings pane used by the menu-bar app, split into General,
/// Recording, Transcription, Dictation, and Assistants tabs.
///
/// Source selection reads from and writes to the same `RecorderMenuModel` as
/// the menu, so the pickers here show the applications and microphones that
/// exist right now, by name, and a choice made in either place is the one that
/// gets remembered.
public struct ScribeSettingsView: View {
    @ObservedObject private var settings: ScribeSettings
    @ObservedObject private var sources: RecorderMenuModel
    /// Absent in a build without detection; the section is then not shown.
    private let meetingDetector: MeetingDetector?
    /// Absent in a build without calendar naming; the section is then not shown.
    private let calendar: CalendarMeetingService?
    /// Absent only when the vocabulary store could not be opened; Settings then
    /// hides the section rather than showing an editor that can save nothing.
    private let vocabulary: VocabularyViewModel?
    private let permissions: PermissionService?
    /// Requests from elsewhere in the app to open Settings at one section.
    @ObservedObject private var focus: SettingsFocusModel
    @State private var highlightedSection: SettingsSection?
    @State private var selectedTab: SettingsTab = .general
    @State private var dictationAccess = DictationAccess.current()
    @ObservedObject private var modelInstaller: TranscriptionModelInstaller
    @StateObject private var shortcutCapture: ShortcutCaptureModel
    @StateObject private var assistantConnector = AssistantConnectorPackage()

    /// `onShortcutCaptureChange` is called with `true` while a shortcut field is
    /// listening for keys and `false` when it stops, so the owner can take the
    /// registered global shortcuts down and reapply them afterwards.
    public init(
        settings: ScribeSettings,
        sources: RecorderMenuModel,
        meetingDetector: MeetingDetector? = nil,
        calendar: CalendarMeetingService? = nil,
        vocabulary: VocabularyViewModel? = nil,
        permissions: PermissionService? = nil,
        focus: SettingsFocusModel = SettingsFocusModel(),
        onShortcutCaptureChange: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        self.settings = settings
        self.modelInstaller = settings.modelInstaller
        self.sources = sources
        self.meetingDetector = meetingDetector
        self.calendar = calendar
        self.vocabulary = vocabulary
        self.permissions = permissions
        self.focus = focus
        _shortcutCapture = StateObject(wrappedValue: ShortcutCaptureModel(onCaptureChange: onShortcutCaptureChange))
    }

    public var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                // Five tabs only just fit the 560-point pane; keep them tight.
                HStack(spacing: 2) {
                    ForEach(SettingsTab.allCases, id: \.self) { tab in
                        settingsTabButton(tab)
                    }
                }
                .padding(.top, 14)
                .padding(.bottom, 8)

                selectedTabContent
            }
            .onChange(of: focus.requestCount) { showRequestedSection(with: proxy) }
            .onAppear { showRequestedSection(with: proxy) }
        }
        .frame(width: 560, height: 640)
        .animation(.snappy, value: highlightedSection)
        // Enumerated on open, as the menu does, so an application launched after
        // Scribe and a microphone plugged in a moment ago both appear.
        .onAppear { sources.refreshSources() }
        .onAppear { settings.refreshLaunchAtLoginStatus() }
        .onChange(of: selectedTab) { shortcutCapture.stop() }
        .captureDebugMessage(settings.launchAtLoginError, source: "Launch at login")
        .captureDebugMessage(settings.modelsFolderError, source: "Models folder")
        .onDisappear { shortcutCapture.stop() }
    }

    private var selectedTabContent: some View {
        Group {
            switch selectedTab {
            case .general: generalTab
            case .recording: recordingTab
            case .transcription: transcriptionTab
            case .dictation: dictationTab
            case .assistants:
                AssistantSettingsView(
                    settings: settings,
                    package: assistantConnector,
                    permissions: permissions,
                    showDictation: { withAnimation(.snappy) { selectedTab = .dictation } }
                )
            }
        }
    }

    private func settingsTabButton(_ tab: SettingsTab) -> some View {
        let isSelected = selectedTab == tab

        return Button {
            withAnimation(.snappy) { selectedTab = tab }
        } label: {
            Label(tab.title, systemImage: tab.symbol)
                .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    isSelected ? Color.accentColor.opacity(0.14) : .clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityValue(isSelected ? "Selected" : "")
    }

    // MARK: - General

    private var generalTab: some View {
        Form {
            Section("Startup") {
                Toggle(
                    "Launch Scribe at login",
                    isOn: Binding(
                        get: { settings.launchAtLogin },
                        set: { settings.setLaunchAtLogin($0) }
                    )
                )
                if let launchAtLoginError = settings.launchAtLoginError {
                    Text(launchAtLoginError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                } else {
                    Text("Start Scribe automatically when you sign in to your Mac.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Global shortcuts") {
                shortcutField("Start recording", $settings.startShortcut, default: .defaultStart, action: .start)
                shortcutField("Stop recording", $settings.stopShortcut, default: .defaultStop, action: .stop)
                shortcutField(
                    "Paste timestamp",
                    $settings.pasteTimestampShortcut,
                    default: .defaultPasteTimestamp,
                    action: .pasteTimestamp
                )
                shortcutField(
                    "Meeting notes",
                    $settings.meetingNotesShortcut,
                    default: .defaultMeetingNotes,
                    action: .meetingNotes
                )
                Stepper(
                    "Timestamp offset: \(settings.pasteTimestampOffsetSeconds) s earlier",
                    value: $settings.pasteTimestampOffsetSeconds,
                    in: 0...300,
                    step: 5
                )
                Text("Click a shortcut, then press the keys you want; Escape cancels. Include ⌘, ⌃, or ⌥ (function keys work alone). Paste timestamp copies text such as “at 01:23” and pastes it at the cursor in your active app. The time is backed up by the offset because you usually paste after the moment you mean. Pasting needs Accessibility access; until that is granted, the text is still on the clipboard. Meeting notes opens the notes of the recording in progress in a small floating window, over a full-screen meeting too; with nothing recording it only says so. If another app already owns a shortcut, Scribe will show the conflict and keep its menu commands available.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            MessageDebuggingSection()
        }
        .formStyle(.grouped)
    }

    private func shortcutField(
        _ title: String,
        _ binding: Binding<GlobalShortcut>,
        default defaultShortcut: GlobalShortcut,
        action: HotkeyAction
    ) -> some View {
        ShortcutRecorderField(
            title: title,
            shortcut: binding,
            defaultShortcut: defaultShortcut,
            owner: { candidate in
                assignedShortcuts.first { $0.action != action && $0.shortcut == candidate }?.title
            },
            capture: shortcutCapture
        )
    }

    private var assignedShortcuts: [(action: HotkeyAction, title: String, shortcut: GlobalShortcut)] {
        [
            (.start, "Start recording", settings.startShortcut),
            (.stop, "Stop recording", settings.stopShortcut),
            (.pasteTimestamp, "Paste timestamp", settings.pasteTimestampShortcut),
            (.meetingNotes, "Meeting notes", settings.meetingNotesShortcut)
        ]
    }

    // MARK: - Recording

    private var recordingTab: some View {
        let presentation = sources.presentation

        return Form {
            Section {
                Picker("Application", selection: sources.selectedApplication) {
                    Text("None").tag(String?.none)
                    if let unavailable = presentation.unavailableSelectedApplication {
                        Text(InstalledApplicationName.unavailableLabel(for: unavailable)).tag(String?.some(unavailable.id))
                    }
                    ForEach(presentation.applications) { application in
                        Text(application.name).tag(String?.some(application.id))
                    }
                }
                Picker("Microphone", selection: sources.selectedMicrophone) {
                    Text(presentation.systemDefaultMicrophoneLabel).tag(String?.none)
                    if let unavailable = presentation.unavailableSelectedMicrophone {
                        Text(unavailable.label).tag(String?.some(unavailable.id))
                    }
                    ForEach(presentation.microphones) { microphone in
                        Text(microphone.name).tag(String?.some(microphone.id))
                    }
                }
                Text(sourcesFootnote(presentation))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                HStack {
                    Text("Sources")
                    Spacer()
                    Button("Refresh") { sources.refreshSources() }
                        .controlSize(.small)
                }
            }

            Section("Recordings") {
                Toggle("Remove long pauses", isOn: $settings.removeLongPauses)
                Text("For new recordings, shorten the saved audio after recording ends by removing long stretches without speech, such as waiting or typing during a break. Timestamps pasted while recording use the original recording time.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Toggle("Keep recording files for debugging", isOn: $settings.keepRecordingFilesForDebugging)
                Text("Scribe saves recordings and transcripts in the Meeting Transcripts folder. Turn this on to keep the original mic and system audio after the recording has been queued for transcription.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let meetingDetector {
                MeetingDetectionSettingsView(settings: settings, detector: meetingDetector)
            }

            if let calendar {
                CalendarSettingsView(settings: settings, calendar: calendar)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Transcription

    private var transcriptionTab: some View {
        Form {
            Section("Auto Transcribe Folder") {
                HStack {
                    Label(
                        settings.autoTranscribeFolderURL?.path ?? "No folder selected",
                        systemImage: "folder"
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Button("Choose Folder…", systemImage: "folder.badge.plus") {
                        chooseAutoTranscribeFolder()
                    }
                }
                if let error = settings.autoTranscribeFolderError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                Text("Choose the folder Scribe should use as the source for automatic transcription.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if settings.autoTranscribeFolderURL != nil {
                    Button("Clear Folder", role: .destructive) {
                        try? settings.setAutoTranscribeFolder(nil)
                    }
                }
            }

            Section("Processing") {
                Toggle("Transcribe when the final recording is ready", isOn: $settings.transcribeWhenFinalRecordingIsReady)
                Toggle("Identify me from my microphone", isOn: $settings.microphoneSpeakerPrior)
                Text("For remote calls with separate microphone and system tracks. Keep this off for in-room meetings: your microphone may capture other people. Labels are applied only when source evidence is clear.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Picker("Speakers", selection: $settings.transcriptionSpeakerCount) {
                    Text("Automatic").tag(RecorderSpeakerCountPreference.automatic)
                    ForEach(1...12, id: \.self) { count in
                        Text("Exactly \(count)").tag(RecorderSpeakerCountPreference.known(count))
                    }
                }
                Text("Automatic lets diarization choose. An exact count is for meetings you know were captured with that many speakers; it may use FluidAudio’s K-means fallback.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            TranscriptionModelSettingsView(settings: settings, installer: settings.modelInstaller)

            if let vocabulary {
                VocabularySettingsSection(
                    model: vocabulary,
                    isHighlighted: highlightedSection == .vocabulary
                )
                .id(SettingsSection.vocabulary)
            }
        }
        .formStyle(.grouped)
    }

    private func chooseAutoTranscribeFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Folder"
        panel.message = "Choose the folder to use for automatic transcription."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try settings.setAutoTranscribeFolder(url)
        } catch {
            // The setting publishes a human-readable error for the form.
        }
    }

    // MARK: - Dictation

    private var dictationTab: some View {
        Form {
            Section("Dictation") {
                Toggle("Enable dictation", isOn: $settings.dictationEnabled)
                    .disabled(modelInstaller.state != .installed)
                    .onChange(of: settings.dictationEnabled) {
                        guard settings.dictationEnabled else { return }
                        Task { dictationAccess = await permissions?.requestDictationAccess() ?? DictationAccess.current() }
                    }
                Text("Requires Microphone and Accessibility access. Your speech stays on this Mac.")
                    .font(.footnote).foregroundStyle(.secondary)
                PermissionStatusRow(name: "Microphone", allowed: dictationAccess.microphone == .granted, pane: .microphone, permissions: permissions)
                PermissionStatusRow(name: "Accessibility", allowed: dictationAccess.accessibility, pane: .accessibility, permissions: permissions)
                if !dictationAccess.isReady && settings.dictationEnabled {
                    Text("Dictation will start when access is granted.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if settings.dictationEnabled && settings.dictationSecureInputBlocked {
                    Text("Dictation is paused while Secure Keyboard Entry is on")
                        .foregroundStyle(.orange)
                }
                if settings.dictationEnabled && !settings.dictationKeyObserved {
                    Text("Press \(settings.dictationActivationKey.displayName) to check the dictation key. If it is not detected, check your keyboard’s modifier-key mapping.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if modelInstaller.state != .installed {
                    Text("Download the transcription model below to enable dictation.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .id(SettingsSection.dictation)

            TranscriptionModelSettingsView(settings: settings, installer: settings.modelInstaller)

            Section {
                ActivationKeyPicker(
                    title: "Dictation key",
                    selection: $settings.dictationActivationKey,
                    heldKey: settings.assistantActivationKey,
                    heldBy: "assistant"
                )
                ActivationKeyNotes(key: settings.dictationActivationKey, otherKey: settings.assistantActivationKey)
                Text("Hold \(settings.dictationActivationKey.displayName) and speak; release to insert. Double-tap to keep listening; tap again to insert. Escape cancels.")
                    .foregroundStyle(.secondary)
            } header: {
                Text("Dictation key")
            } footer: {
                Text("Voice Assistant uses \(settings.assistantActivationKey.displayName). Change it in Assistants.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("Insertion") {
                Toggle("Add a space before dictated text when needed", isOn: $settings.dictationLeadingSpace)
                Toggle("Add a space after dictated text", isOn: $settings.dictationTrailingSpace)
                Toggle("Restore clipboard after pasting", isOn: $settings.dictationRestoreClipboard)
            }
            Section("Indicator") {
                Picker("Position", selection: $settings.dictationIndicatorPosition) {
                    Text("Near the text cursor").tag("caret")
                    Text("Bottom center").tag("bottom")
                    Text("Off").tag("off")
                }
                Toggle("Live Preview", isOn: $settings.dictationLivePreview)
                Text("Show a read-only draft of recent speech, refreshed every few seconds. Words may change; the full transcript is inserted when you stop. Uses more processing power. If the indicator position is Off, previews appear at the bottom of the screen. Takes effect on your next dictation.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Play a sound when listening starts and stops", isOn: $settings.dictationPlaySounds)
                if settings.dictationPlaySounds {
                    Slider(value: $settings.dictationSoundVolume, in: 0...1) {
                        Text("Indicator sound volume")
                    }
                    Text("Adjusts the start and stop sounds independently of system volume.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Language") {
                Picker("Language", selection: $settings.dictationLanguage) {
                    Text("Automatic").tag("automatic")
                    Text("English").tag("en")
                }
            }
            Section("Advanced") {
                Toggle("Keep model loaded while dictation is on", isOn: $settings.dictationKeepModelLoaded)
                if !settings.dictationKeepModelLoaded {
                    Stepper("Unload after \(settings.dictationIdleUnloadMinutes) minutes idle", value: $settings.dictationIdleUnloadMinutes, in: 1...60)
                }
                Stepper("Double-tap speed: \(settings.dictationDoubleTapMs) ms", value: $settings.dictationDoubleTapMs, in: 250...700, step: 25)
                Stepper("Hold threshold: \(settings.dictationHoldThresholdMs) ms", value: $settings.dictationHoldThresholdMs, in: 200...600, step: 25)
                Stepper("Maximum dictation: \(settings.dictationMaxDictationMinutes) minutes", value: $settings.dictationMaxDictationMinutes, in: 1...5)
                Toggle("Stop after 3 seconds of silence", isOn: $settings.dictationSilenceAutoStop)
            }
        }
        .formStyle(.grouped)
        .task {
            while !Task.isCancelled {
                dictationAccess = permissions?.dictationAccess() ?? DictationAccess.current()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Scrolls to whatever asked to be shown and marks it briefly.
    ///
    /// The mark matters more than the scroll: a person who pressed "Vocabulary"
    /// in the transcript window arrives on a tab of several sections and needs
    /// to be told which one answered them.
    private func showRequestedSection(with proxy: ScrollViewProxy) {
        guard let section = focus.section else { return }
        focus.clear()
        let tab = SettingsTab(containing: section)
        var switchesTab = selectedTab != tab
        selectedTab = tab
        // The assistant's rows live in one segment of their tab; pick it first.
        if section == .assistant, settings.assistantsPane != .voiceAssistant {
            settings.assistantsPane = .voiceAssistant
            switchesTab = true
        }
        highlightedSection = section
        Task {
            // A tab that was not showing has to lay out before its rows exist
            // to scroll to.
            if switchesTab { try? await Task.sleep(for: .milliseconds(100)) }
            withAnimation(.snappy) { proxy.scrollTo(section, anchor: .top) }
            try? await Task.sleep(for: .seconds(3))
            if highlightedSection == section { highlightedSection = nil }
        }
    }

    private func sourcesFootnote(_ presentation: MenuPresentation) -> String {
        var lines = [
            "Scribe records one application's audio alongside the microphone. Only applications that are running now are listed; open the meeting application first if it is missing.",
        ]
        if presentation.applications.isEmpty, presentation.permissionPrompt != nil {
            lines.append("Applications appear once Screen & System Audio Recording access is granted.")
        }
        lines.append("System Default follows whichever input macOS has selected when the recording starts.")
        return lines.joined(separator: " ")
    }
}

/// The tabs Settings is split into: the app itself, capturing audio, turning
/// that audio into a transcript, dictation, and connecting AI assistants.
enum SettingsTab: Hashable, CaseIterable {
    case general
    case recording
    case transcription
    case dictation
    case assistants

    var title: String {
        switch self {
        case .general: "General"
        case .recording: "Recording"
        case .transcription: "Transcription"
        case .dictation: "Dictation"
        case .assistants: "Assistants"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .recording: "record.circle"
        case .transcription: "text.quote"
        case .dictation: "waveform"
        case .assistants: "sparkles"
        }
    }

    init(containing section: SettingsSection) {
        switch section {
        case .vocabulary: self = .transcription
        case .dictation: self = .dictation
        case .assistant: self = .assistants
        }
    }
}
