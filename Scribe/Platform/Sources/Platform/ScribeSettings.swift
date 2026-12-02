import Combine
import Foundation

/// The persistent preferences used by the menu-bar workflow.
///
/// The recordings directory is represented by a security-scoped bookmark rather
/// than a path so the same preference continues to work in a sandboxed build.
@MainActor
public final class ScribeSettings: ObservableObject {
    public nonisolated static let defaultRecordingsFolderURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Meeting Recordings", isDirectory: true)

    public nonisolated static let defaultModelsFolderURL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Scribe/Models", isDirectory: true)

    @Published public private(set) var modelsFolderURL: URL
    @Published public private(set) var modelsFolderError: String?
    public let vocabularyInstaller: TranscriptionModelInstaller
    public let modelInstaller: TranscriptionModelInstaller

    @Published public private(set) var recordingsFolderURL: URL
    @Published public private(set) var recordingsFolderError: ScribeSettingsError?
    @Published public private(set) var autoTranscribeFolderURL: URL?
    @Published public private(set) var autoTranscribeFolderError: String?
    @Published public var rememberedApplicationBundleIdentifier: String? {
        didSet { storeOptionalString(rememberedApplicationBundleIdentifier, forKey: Key.applicationBundleIdentifier) }
    }
    @Published public var rememberedMicrophoneID: String? {
        didSet { storeOptionalString(rememberedMicrophoneID, forKey: Key.microphoneID) }
    }
    @Published public var rememberedRecordingMode: RecordingMode {
        didSet { defaults.set(rememberedRecordingMode.rawValue, forKey: Key.recordingMode) }
    }
    @Published public var startShortcut: GlobalShortcut {
        didSet { storeShortcut(startShortcut, forKey: Key.startShortcut) }
    }
    @Published public var stopShortcut: GlobalShortcut {
        didSet { storeShortcut(stopShortcut, forKey: Key.stopShortcut) }
    }
    @Published public var pasteTimestampShortcut: GlobalShortcut {
        didSet { storeShortcut(pasteTimestampShortcut, forKey: Key.pasteTimestampShortcut) }
    }
    /// Opens the live recording's notes in the floating panel.
    @Published public var meetingNotesShortcut: GlobalShortcut {
        didSet { storeShortcut(meetingNotesShortcut, forKey: Key.meetingNotesShortcut) }
    }
    /// Seconds Paste Timestamp backs up from the elapsed clock, since a note is
    /// usually pasted just after the moment it describes.
    @Published public var pasteTimestampOffsetSeconds: Int {
        didSet { defaults.set(pasteTimestampOffsetSeconds, forKey: Key.pasteTimestampOffsetSeconds) }
    }
    @Published public var transcribeWhenFinalRecordingIsReady: Bool {
        didSet { defaults.set(transcribeWhenFinalRecordingIsReady, forKey: Key.transcribeWhenFinalRecordingIsReady) }
    }
    @Published public var removeLongPauses: Bool {
        didSet { defaults.set(removeLongPauses, forKey: Key.removeLongPauses) }
    }
    /// Retains the recorder-owned session directory after its final mix has
    /// been copied into the transcript store. Off by default so successful
    /// transcription handoffs do not keep the raw component tracks forever.
    @Published public var keepRecordingFilesForDebugging: Bool {
        didSet { defaults.set(keepRecordingFilesForDebugging, forKey: Key.keepRecordingFilesForDebugging) }
    }
    /// The diarization constraint used for new imports and recorder handoffs.
    /// Automatic remains the default because attendance is not evidence that
    /// every invited person spoke or was captured.
    @Published public var microphoneSpeakerPrior: Bool {
        didSet { defaults.set(microphoneSpeakerPrior, forKey: "scribe.settings.microphoneSpeakerPrior") }
    }
    @Published public var transcriptionSpeakerCount: RecorderSpeakerCountPreference {
        didSet { defaults.set(transcriptionSpeakerCount.persistedValue, forKey: Key.transcriptionSpeakerCount) }
    }
    @Published public private(set) var launchAtLogin: Bool
    @Published public private(set) var launchAtLoginError: String?
    /// True once the person has been through the first-run setup window. The
    /// window covers more than permissions (model download, Login Items), so it
    /// is shown once even when macOS already granted everything, and afterwards
    /// only when a permission is missing.
    @Published public private(set) var hasCompletedFirstRunSetup: Bool

    // MARK: Meeting detection

    /// The master switch for noticing calls. On by default.
    @Published public var meetingDetectionEnabled: Bool {
        didSet { defaults.set(meetingDetectionEnabled, forKey: Key.meetingDetectionEnabled) }
    }
    /// Finishes a recording started from the meeting chip when its detected
    /// call ends. Opt-in because an automatic finalization should never be a
    /// surprise, even though detection has its own reconnect grace period.
    @Published public var stopRecordingWhenMeetingEnds: Bool {
        didSet { defaults.set(stopRecordingWhenMeetingEnds, forKey: Key.stopRecordingWhenMeetingEnds) }
    }
    /// Catalog applications the person has unchecked. Stored as the exceptions
    /// so every application, including one added to the catalog by a later
    /// update, is watched until someone says otherwise.
    @Published public private(set) var disabledMeetingApplicationIDs: Set<String> {
        didSet { defaults.set(disabledMeetingApplicationIDs.sorted(), forKey: Key.disabledMeetingApplicationIDs) }
    }
    /// Browser hosts that count as a meeting, as bare lower-case domains.
    @Published public private(set) var meetingDomains: [String] {
        didSet { defaults.set(meetingDomains, forKey: Key.meetingDomains) }
    }

    // MARK: Dictation

    @Published public var dictationEnabled: Bool {
        didSet { defaults.set(dictationEnabled, forKey: Key.dictationEnabled) }
    }
    @Published public private(set) var dictationSecureInputBlocked = false
    @Published public var dictationActivationKey: DictationActivationKey {
        didSet {
            defaults.set(dictationActivationKey.rawValue, forKey: Key.dictationActivationKey)
            if oldValue != dictationActivationKey { dictationKeyObserved = false }
            // The Settings pickers grey out the other mode's key, so this only
            // runs for a programmatic change; the assistant yields either way.
            if dictationActivationKey == assistantActivationKey {
                assistantActivationKey = Self.firstFreeKey(avoiding: dictationActivationKey)
                assistantKeyWasMoved = true
            }
        }
    }
    @Published public private(set) var dictationKeyObserved = false

    public func setDictationSecureInputBlocked(_ blocked: Bool) {
        dictationSecureInputBlocked = blocked
    }

    public func noteDictationKey() {
        if !dictationKeyObserved { dictationKeyObserved = true }
    }
    @Published public var dictationLeadingSpace: Bool {
        didSet { defaults.set(dictationLeadingSpace, forKey: Key.dictationLeadingSpace) }
    }
    @Published public var dictationTrailingSpace: Bool {
        didSet { defaults.set(dictationTrailingSpace, forKey: Key.dictationTrailingSpace) }
    }
    @Published public var dictationRestoreClipboard: Bool {
        didSet { defaults.set(dictationRestoreClipboard, forKey: Key.dictationRestoreClipboard) }
    }
    @Published public var dictationIndicatorPosition: String {
        didSet { defaults.set(dictationIndicatorPosition, forKey: Key.dictationIndicatorPosition) }
    }
    @Published public var dictationLivePreview: Bool {
        didSet { defaults.set(dictationLivePreview, forKey: Key.dictationLivePreview) }
    }
    @Published public var dictationPlaySounds: Bool {
        didSet { defaults.set(dictationPlaySounds, forKey: Key.dictationPlaySounds) }
    }
    @Published public var dictationSoundVolume: Double {
        didSet { defaults.set(dictationSoundVolume, forKey: Key.dictationSoundVolume) }
    }
    @Published public var dictationLanguage: String {
        didSet { defaults.set(dictationLanguage, forKey: Key.dictationLanguage) }
    }
    @Published public var dictationKeepModelLoaded: Bool {
        didSet { defaults.set(dictationKeepModelLoaded, forKey: Key.dictationKeepModelLoaded) }
    }
    @Published public var dictationIdleUnloadMinutes: Int {
        didSet { defaults.set(dictationIdleUnloadMinutes, forKey: Key.dictationIdleUnloadMinutes) }
    }
    @Published public var dictationDoubleTapMs: Int {
        didSet { defaults.set(dictationDoubleTapMs, forKey: Key.dictationDoubleTapMs) }
    }
    @Published public var dictationHoldThresholdMs: Int {
        didSet { defaults.set(dictationHoldThresholdMs, forKey: Key.dictationHoldThresholdMs) }
    }
    @Published public var dictationMaxDictationMinutes: Int {
        didSet { defaults.set(dictationMaxDictationMinutes, forKey: Key.dictationMaxDictationMinutes) }
    }
    @Published public var dictationSilenceAutoStop: Bool {
        didSet { defaults.set(dictationSilenceAutoStop, forKey: Key.dictationSilenceAutoStop) }
    }

    // MARK: Voice assistant

    /// Holding the assistant key sends a spoken instruction to the chosen
    /// account. Off by default: nothing is sent until the person turns it on.
    @Published public var assistantEnabled: Bool {
        didSet { defaults.set(assistantEnabled, forKey: Key.assistantEnabled) }
    }
    /// Never the dictation key. A choice that would match it is refused, and
    /// a stored clash is resolved on load by moving this key, not dictation's.
    @Published public var assistantActivationKey: DictationActivationKey {
        didSet {
            if assistantActivationKey == dictationActivationKey {
                assistantActivationKey = oldValue
                return
            }
            defaults.set(assistantActivationKey.rawValue, forKey: Key.assistantActivationKey)
            if oldValue != assistantActivationKey {
                assistantKeyObserved = false
                assistantKeyWasMoved = false
            }
        }
    }
    @Published public private(set) var assistantKeyObserved = false
    /// True after Scribe moved the assistant key off the dictation key, until
    /// the person picks a key or dismisses the notice.
    @Published public private(set) var assistantKeyWasMoved = false
    /// The Assistants tab's segment, remembered between openings.
    @Published public var assistantsPane: AssistantsPane {
        didSet { defaults.set(assistantsPane.rawValue, forKey: Key.assistantsPane) }
    }

    /// Which account the assistant sends to. Its secrets (tokens, API key)
    /// live in the Keychain; settings hold nothing secret.
    @Published public var assistantAccountType: AssistantAccountType {
        didSet { defaults.set(assistantAccountType.rawValue, forKey: Key.assistantAccountType) }
    }
    /// The ChatGPT model slug, nil until the account's model list first loads
    /// and picks the default (GPT-6 Luna (light) when offered).
    @Published public var assistantChatGPTModel: String? {
        didSet { defaults.set(assistantChatGPTModel, forKey: Key.assistantChatGPTModel) }
    }
    /// The chosen ChatGPT model's display name, shown before the list reloads.
    @Published public var assistantChatGPTModelName: String? {
        didSet { defaults.set(assistantChatGPTModelName, forKey: Key.assistantChatGPTModelName) }
    }
    /// The provider the API-key account sends to, e.g. "openai" or "anthropic"
    /// (an `AssistProvider` raw value; each provider's key is its own Keychain item).
    @Published public var assistantAPIProvider: String {
        didSet { defaults.set(assistantAPIProvider, forKey: Key.assistantAPIProvider) }
    }
    /// The model chosen for each API-key provider, by provider. A provider
    /// missing here uses its default model.
    @Published public var assistantAPIModels: [String: String] {
        didSet { defaults.set(assistantAPIModels, forKey: Key.assistantAPIModels) }
    }
    /// The base URL of the custom OpenAI-compatible endpoint, as typed
    /// (e.g. "http://localhost:11434/v1" for Ollama). Empty until entered.
    @Published public var assistantCustomEndpointURL: String {
        didSet { storeOptionalString(assistantCustomEndpointURL, forKey: Key.assistantCustomEndpointURL) }
    }
    /// The signed-in ChatGPT plan and account, cached for display only.
    @Published public var assistantChatGPTPlan: String? {
        didSet { defaults.set(assistantChatGPTPlan, forKey: Key.assistantChatGPTPlan) }
    }
    @Published public var assistantChatGPTAccountLabel: String? {
        didSet { defaults.set(assistantChatGPTAccountLabel, forKey: Key.assistantChatGPTAccountLabel) }
    }
    /// The three sources, all on by default.
    @Published public var assistantUsesSelection: Bool {
        didSet { defaults.set(assistantUsesSelection, forKey: Key.assistantUsesSelection) }
    }
    @Published public var assistantUsesCopiedText: Bool {
        didSet { defaults.set(assistantUsesCopiedText, forKey: Key.assistantUsesCopiedText) }
    }
    @Published public var assistantUsesScreenText: Bool {
        didSet { defaults.set(assistantUsesScreenText, forKey: Key.assistantUsesScreenText) }
    }
    @Published public var assistantResultMode: AssistantResultMode {
        didSet { defaults.set(assistantResultMode.rawValue, forKey: Key.assistantResultMode) }
    }
    /// The cap on the three source blocks together, in characters.
    @Published public var assistantSourceCharacterLimit: Int {
        didSet {
            let clamped = Self.clampedSourceLimit(assistantSourceCharacterLimit)
            if clamped != assistantSourceCharacterLimit {
                assistantSourceCharacterLimit = clamped
                return
            }
            defaults.set(assistantSourceCharacterLimit, forKey: Key.assistantSourceCharacterLimit)
        }
    }
    /// The person's edited system prompt; nil sends the built-in one.
    @Published public var assistantSystemPrompt: String? {
        didSet { defaults.set(assistantSystemPrompt, forKey: Key.assistantSystemPrompt) }
    }

    public nonisolated static let defaultSourceCharacterLimit = 40_000
    public nonisolated static let sourceCharacterLimitRange = 4_000...200_000

    nonisolated static func clampedSourceLimit(_ value: Int) -> Int {
        min(max(value, sourceCharacterLimitRange.lowerBound), sourceCharacterLimitRange.upperBound)
    }

    public func noteAssistantKey() {
        if !assistantKeyObserved { assistantKeyObserved = true }
    }

    public func dismissAssistantKeyNotice() {
        assistantKeyWasMoved = false
    }

    /// The first entry in list order that is not `key`.
    public nonisolated static func firstFreeKey(avoiding key: DictationActivationKey) -> DictationActivationKey {
        DictationActivationKey.allCases.first { $0 != key } ?? .rightShift
    }

    // MARK: Calendar

    /// Names recordings and transcripts after the Apple Calendar meeting in
    /// progress when they start. Off by default: it needs calendar access, and
    /// that is a question to ask only once the person has chosen the feature.
    @Published public var useCalendarMeetingNames: Bool {
        didSet { defaults.set(useCalendarMeetingNames, forKey: Key.useCalendarMeetingNames) }
    }

    // MARK: Agent folders

    /// Folders a person has connected for handing transcripts to a coding
    /// agent, most recently connected first. Held as security-scoped bookmarks
    /// for the same reason the recordings folder is: a chosen folder has to
    /// keep working across launches, and in a sandboxed build a path alone
    /// would not.
    @Published public private(set) var agentFolderURLs: [URL]
    /// Why the last connect attempt did not take, or nil.
    @Published public private(set) var agentFolderError: String?

    public init(
        defaults: UserDefaults = .standard,
        defaultRecordingsFolderURL: URL = ScribeSettings.defaultRecordingsFolderURL,
        fileManager: FileManager = .default,
        modelManifestURL: URL? = Bundle.main.url(forResource: "model_manifest", withExtension: "json"),
        loginItemManager: LoginItemManaging = SystemLoginItemManager(),
        createDefaultRecordingsFolder: Bool = true
    ) {
        self.defaults = defaults
        self.defaultRecordingsFolderURL = defaultRecordingsFolderURL
        self.fileManager = fileManager
        self.loginItemManager = loginItemManager
        modelInstaller = TranscriptionModelInstaller(manifestURL: modelManifestURL)
        vocabularyInstaller = TranscriptionModelInstaller(manifestURL: modelManifestURL, group: .vocabulary)
        do {
            modelsFolderURL = try Self.resolveBookmark(from: defaults, fileManager: fileManager, key: Key.modelsFolderBookmark)
                ?? Self.defaultModelsFolderURL
        } catch {
            modelsFolderURL = Self.defaultModelsFolderURL
            modelsFolderError = "The saved models folder could not be opened. Choose it again: \(error.localizedDescription)"
        }

        rememberedApplicationBundleIdentifier = defaults.string(forKey: Key.applicationBundleIdentifier)
        rememberedMicrophoneID = defaults.string(forKey: Key.microphoneID)
        rememberedRecordingMode = defaults.string(forKey: Key.recordingMode).flatMap(RecordingMode.init(rawValue:)) ?? .systemAudioAndMicrophone
        startShortcut = Self.loadShortcut(from: defaults, key: Key.startShortcut) ?? .defaultStart
        stopShortcut = Self.loadShortcut(from: defaults, key: Key.stopShortcut) ?? .defaultStop
        pasteTimestampShortcut = Self.loadShortcut(from: defaults, key: Key.pasteTimestampShortcut) ?? .defaultPasteTimestamp
        meetingNotesShortcut = Self.loadShortcut(from: defaults, key: Key.meetingNotesShortcut) ?? .defaultMeetingNotes
        pasteTimestampOffsetSeconds = min(max(defaults.object(forKey: Key.pasteTimestampOffsetSeconds) as? Int ?? 30, 0), 300)
        transcribeWhenFinalRecordingIsReady = defaults.object(forKey: Key.transcribeWhenFinalRecordingIsReady) as? Bool ?? false
        removeLongPauses = defaults.bool(forKey: Key.removeLongPauses)
        keepRecordingFilesForDebugging = defaults.object(forKey: Key.keepRecordingFilesForDebugging) as? Bool ?? false
        microphoneSpeakerPrior = defaults.bool(forKey: "scribe.settings.microphoneSpeakerPrior")
        transcriptionSpeakerCount = RecorderSpeakerCountPreference(
            persistedValue: defaults.object(forKey: Key.transcriptionSpeakerCount)
        )
        launchAtLogin = loginItemManager.status == .enabled
        launchAtLoginError = nil
        hasCompletedFirstRunSetup = defaults.bool(forKey: Key.firstRunSetupCompleted)
        meetingDetectionEnabled = defaults.object(forKey: Key.meetingDetectionEnabled) as? Bool ?? true
        stopRecordingWhenMeetingEnds = defaults.object(forKey: Key.stopRecordingWhenMeetingEnds) as? Bool ?? false
        disabledMeetingApplicationIDs = Set(defaults.stringArray(forKey: Key.disabledMeetingApplicationIDs) ?? [])
        meetingDomains = defaults.stringArray(forKey: Key.meetingDomains) ?? MeetingDomain.defaults
        useCalendarMeetingNames = defaults.object(forKey: Key.useCalendarMeetingNames) as? Bool ?? false
        dictationEnabled = defaults.object(forKey: Key.dictationEnabled) as? Bool ?? false
        let dictationKey = defaults.string(forKey: Key.dictationActivationKey)
            .flatMap(DictationActivationKey.init(rawValue:)) ?? .rightCommand
        dictationActivationKey = dictationKey
        dictationLeadingSpace = defaults.object(forKey: Key.dictationLeadingSpace) as? Bool ?? true
        dictationTrailingSpace = defaults.object(forKey: Key.dictationTrailingSpace) as? Bool ?? false
        dictationRestoreClipboard = defaults.object(forKey: Key.dictationRestoreClipboard) as? Bool ?? true
        dictationIndicatorPosition = defaults.string(forKey: Key.dictationIndicatorPosition) ?? "caret"
        dictationLivePreview = defaults.bool(forKey: Key.dictationLivePreview)
        dictationPlaySounds = defaults.object(forKey: Key.dictationPlaySounds) as? Bool ?? false
        dictationSoundVolume = min(1, max(0, defaults.object(forKey: Key.dictationSoundVolume) as? Double ?? 1))
        dictationLanguage = defaults.string(forKey: Key.dictationLanguage) ?? "automatic"
        dictationKeepModelLoaded = defaults.object(forKey: Key.dictationKeepModelLoaded) as? Bool ?? true
        dictationIdleUnloadMinutes = defaults.object(forKey: Key.dictationIdleUnloadMinutes) as? Int ?? 10
        dictationDoubleTapMs = defaults.object(forKey: Key.dictationDoubleTapMs) as? Int ?? 400
        dictationHoldThresholdMs = defaults.object(forKey: Key.dictationHoldThresholdMs) as? Int ?? 300
        dictationMaxDictationMinutes = min(max(defaults.object(forKey: Key.dictationMaxDictationMinutes) as? Int ?? 5, 1), 5)
        dictationSilenceAutoStop = defaults.object(forKey: Key.dictationSilenceAutoStop) as? Bool ?? false
        assistantEnabled = defaults.object(forKey: Key.assistantEnabled) as? Bool ?? false
        let storedAssistantKey = defaults.string(forKey: Key.assistantActivationKey).flatMap(DictationActivationKey.init(rawValue:))
        var assistantKey = storedAssistantKey ?? .rightShift
        var movedStoredAssistantKey = false
        if assistantKey == dictationKey {
            assistantKey = Self.firstFreeKey(avoiding: dictationKey)
            // Only a key the person (or an old build) stored is worth a notice;
            // the default simply starts somewhere free.
            if storedAssistantKey != nil {
                defaults.set(assistantKey.rawValue, forKey: Key.assistantActivationKey)
                movedStoredAssistantKey = true
            }
        }
        assistantActivationKey = assistantKey
        assistantsPane = defaults.string(forKey: Key.assistantsPane).flatMap(AssistantsPane.init(rawValue:)) ?? .voiceAssistant
        assistantAccountType = defaults.string(forKey: Key.assistantAccountType).flatMap(AssistantAccountType.init(rawValue:)) ?? .chatGPT
        assistantChatGPTModel = defaults.string(forKey: Key.assistantChatGPTModel)
        assistantChatGPTModelName = defaults.string(forKey: Key.assistantChatGPTModelName)
        assistantAPIProvider = defaults.string(forKey: Key.assistantAPIProvider) ?? "openai"
        if let models = defaults.dictionary(forKey: Key.assistantAPIModels) as? [String: String] {
            assistantAPIModels = models
        } else {
            // Migrate the old OpenAI choice into the per-provider dictionary.
            let models = defaults.string(forKey: Key.legacyAssistantAPIKeyModel).map { ["openai": $0] } ?? [:]
            if !models.isEmpty {
                defaults.set(models, forKey: Key.assistantAPIModels)
            }
            assistantAPIModels = models
        }
        assistantCustomEndpointURL = defaults.string(forKey: Key.assistantCustomEndpointURL) ?? ""
        assistantChatGPTPlan = defaults.string(forKey: Key.assistantChatGPTPlan)
        assistantChatGPTAccountLabel = defaults.string(forKey: Key.assistantChatGPTAccountLabel)
        assistantUsesSelection = defaults.object(forKey: Key.assistantUsesSelection) as? Bool ?? true
        assistantUsesCopiedText = defaults.object(forKey: Key.assistantUsesCopiedText) as? Bool ?? true
        assistantUsesScreenText = defaults.object(forKey: Key.assistantUsesScreenText) as? Bool ?? true
        assistantResultMode = defaults.string(forKey: Key.assistantResultMode).flatMap(AssistantResultMode.init(rawValue:)) ?? .insert
        assistantSourceCharacterLimit = Self.clampedSourceLimit(defaults.object(forKey: Key.assistantSourceCharacterLimit) as? Int ?? Self.defaultSourceCharacterLimit)
        assistantSystemPrompt = defaults.string(forKey: Key.assistantSystemPrompt)
        // A folder that has been moved or deleted is dropped from the list
        // rather than resolved to something else: the send sheet offers what is
        // still there, and connecting it again is one button away.
        agentFolderURLs = Self.resolveBookmarks(from: defaults, key: Key.agentFolderBookmarks)
        agentFolderError = nil
        assistantKeyWasMoved = movedStoredAssistantKey

        recordingsFolderURL = defaultRecordingsFolderURL
        autoTranscribeFolderURL = nil
        modelInstaller.refresh(directory: modelsFolderURL)
        vocabularyInstaller.refresh(directory: modelsFolderURL)

        do {
            recordingsFolderURL = try Self.resolveBookmark(from: defaults, fileManager: fileManager)
                ?? defaultRecordingsFolderURL
        } catch {
            recordingsFolderURL = defaultRecordingsFolderURL
            recordingsFolderError = .invalidBookmark(error.localizedDescription)
            return
        }
        recordingsFolderError = nil

        do {
            autoTranscribeFolderURL = try Self.resolveBookmark(
                from: defaults,
                fileManager: fileManager,
                key: Key.autoTranscribeFolderBookmark
            )
            autoTranscribeFolderError = nil
        } catch {
            autoTranscribeFolderURL = nil
            autoTranscribeFolderError = "The saved auto transcribe folder could not be opened. Choose it again: \(error.localizedDescription)"
        }

        // Store the default as a bookmark immediately, not only after the user
        // changes it. This makes a relaunch behave the same as a selected folder.
        if createDefaultRecordingsFolder, defaults.data(forKey: Key.recordingsFolderBookmark) == nil {
            do {
                try setRecordingsFolder(defaultRecordingsFolderURL)
            } catch {
                recordingsFolderError = error as? ScribeSettingsError ?? .cannotCreateBookmark(error.localizedDescription)
            }
        }
    }

    /// Updates macOS Login Items and reflects the result in the settings UI.
    /// The system service is authoritative because approval can also change in
    /// System Settings while Scribe is not running.
    public func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginError = nil

        do {
            if enabled {
                try loginItemManager.register()
            } else {
                try loginItemManager.unregister()
            }
            refreshLaunchAtLoginStatus()
            if enabled, !launchAtLogin {
                launchAtLoginError = launchAtLoginStatusMessage
            }
        } catch {
            refreshLaunchAtLoginStatus()
            launchAtLoginError = error.localizedDescription
        }
    }

    /// Re-reads the system state after returning from Login Items settings.
    public func refreshLaunchAtLoginStatus() {
        launchAtLogin = loginItemManager.status == .enabled
    }

    /// Records that the first-run setup window was dismissed. Skipped steps are
    /// still reachable from Settings, so dismissing is enough to count.
    public func markFirstRunSetupCompleted() {
        hasCompletedFirstRunSetup = true
        defaults.set(true, forKey: Key.firstRunSetupCompleted)
    }

    public var launchAtLoginStatusMessage: String {
        switch loginItemManager.status {
        case .requiresApproval:
            "Approve Scribe in System Settings > General > Login Items."
        case .notFound:
            "Scribe must be installed as an app before it can launch at login."
        case .notRegistered, .enabled:
            "Scribe could not be registered to launch at login."
        }
    }

    /// Persists a folder selection as a security-scoped bookmark.
    public func setRecordingsFolder(_ url: URL) throws {
        let standardizedURL = url.standardizedFileURL
        do {
            try fileManager.createDirectory(at: standardizedURL, withIntermediateDirectories: true)
            let bookmark = try standardizedURL.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            defaults.set(bookmark, forKey: Key.recordingsFolderBookmark)
            recordingsFolderURL = standardizedURL
            recordingsFolderError = nil
        } catch {
            let settingsError = ScribeSettingsError.cannotCreateBookmark(error.localizedDescription)
            recordingsFolderError = settingsError
            throw settingsError
        }
    }

    /// Saves the folder selected for automatic transcription as a
    /// security-scoped bookmark. `nil` clears the selection.
    public func setAutoTranscribeFolder(_ url: URL?) throws {
        guard let url else {
            defaults.removeObject(forKey: Key.autoTranscribeFolderBookmark)
            autoTranscribeFolderURL = nil
            autoTranscribeFolderError = nil
            return
        }

        let standardizedURL = url.standardizedFileURL
        do {
            let bookmark = try standardizedURL.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            defaults.set(bookmark, forKey: Key.autoTranscribeFolderBookmark)
            autoTranscribeFolderURL = standardizedURL
            autoTranscribeFolderError = nil
        } catch {
            autoTranscribeFolderError = "The folder could not be saved: \(error.localizedDescription)"
            throw error
        }
    }

    /// Selecting a new root leaves existing models in place. The installer
    /// recognizes a complete installation there or offers to download it.
    public func setModelsFolder(_ url: URL) throws {
        guard !modelInstaller.isBusy, !vocabularyInstaller.isBusy else { throw ModelInstallationError("Wait for model setup to finish or cancel the download first.") }
        let url = url.standardizedFileURL
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        let bookmark = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(bookmark, forKey: Key.modelsFolderBookmark)
        modelsFolderURL = url
        modelsFolderError = nil
        modelInstaller.refresh(directory: url)
        vocabularyInstaller.refresh(directory: url)
    }

    // MARK: Meeting detection

    public func isMeetingDetectionEnabled(for application: MeetingApplication) -> Bool {
        !disabledMeetingApplicationIDs.contains(application.id)
    }

    public func setMeetingDetection(_ enabled: Bool, for application: MeetingApplication) {
        if enabled {
            disabledMeetingApplicationIDs.remove(application.id)
        } else {
            disabledMeetingApplicationIDs.insert(application.id)
        }
    }

    /// Adds a domain from whatever was typed. Returns the stored form, or `nil`
    /// when the text held no usable host. Duplicates are ignored.
    @discardableResult
    public func addMeetingDomain(_ input: String) -> String? {
        guard let domain = MeetingDomain.normalize(input) else { return nil }
        if !meetingDomains.contains(domain) { meetingDomains.append(domain) }
        return domain
    }

    public func removeMeetingDomain(_ domain: String) {
        meetingDomains.removeAll { $0 == domain }
    }

    /// Restores the built-in list, for a person who deleted `meet.google.com`
    /// and wants it back without retyping.
    public func resetMeetingDomains() {
        meetingDomains = MeetingDomain.defaults
    }

    // MARK: Agent folders

    /// Remembers a folder an agent may be started in. An already-connected
    /// folder moves to the front rather than appearing twice, so the list stays
    /// in the order the person last reached for.
    @discardableResult
    public func connectAgentFolder(_ url: URL) -> URL? {
        let standardizedURL = url.standardizedFileURL
        do {
            let bookmark = try standardizedURL.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            var bookmarks = defaults.array(forKey: Key.agentFolderBookmarks) as? [Data] ?? []
            var urls = agentFolderURLs
            if let existing = urls.firstIndex(of: standardizedURL) {
                urls.remove(at: existing)
                if bookmarks.indices.contains(existing) { bookmarks.remove(at: existing) }
            }
            urls.insert(standardizedURL, at: 0)
            bookmarks.insert(bookmark, at: 0)
            defaults.set(bookmarks, forKey: Key.agentFolderBookmarks)
            agentFolderURLs = urls
            agentFolderError = nil
            return standardizedURL
        } catch {
            agentFolderError = ScribeSettingsError.cannotCreateBookmark(error.localizedDescription).localizedDescription
            return nil
        }
    }

    /// Forgets a connected folder. The folder itself is left alone.
    public func disconnectAgentFolder(_ url: URL) {
        guard let index = agentFolderURLs.firstIndex(of: url.standardizedFileURL) else { return }
        var bookmarks = defaults.array(forKey: Key.agentFolderBookmarks) as? [Data] ?? []
        if bookmarks.indices.contains(index) { bookmarks.remove(at: index) }
        defaults.set(bookmarks, forKey: Key.agentFolderBookmarks)
        agentFolderURLs.remove(at: index)
        agentFolderError = nil
    }

    /// Executes a short file operation while the persisted security scope is open.
    public func withRecordingsFolderAccess<Result>(_ operation: (URL) throws -> Result) rethrows -> Result {
        let didStartAccessing = recordingsFolderURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                recordingsFolderURL.stopAccessingSecurityScopedResource()
            }
        }
        return try operation(recordingsFolderURL)
    }

    private enum Key {
        static let modelsFolderBookmark = "scribe.settings.modelsFolderBookmark"
        static let recordingsFolderBookmark = "scribe.settings.recordingsFolderBookmark"
        static let autoTranscribeFolderBookmark = "scribe.settings.autoTranscribeFolderBookmark"
        static let applicationBundleIdentifier = "scribe.settings.rememberedApplicationBundleIdentifier"
        static let microphoneID = "scribe.settings.rememberedMicrophoneID"
        static let recordingMode = "scribe.settings.rememberedRecordingMode"
        static let startShortcut = "scribe.settings.startShortcut"
        static let stopShortcut = "scribe.settings.stopShortcut"
        static let pasteTimestampShortcut = "scribe.settings.copyTimestampShortcut"
        static let pasteTimestampOffsetSeconds = "scribe.settings.pasteTimestampOffsetSeconds"
        static let meetingNotesShortcut = "scribe.settings.meetingNotesShortcut"
        static let transcribeWhenFinalRecordingIsReady = "scribe.settings.transcribeWhenFinalRecordingIsReady"
        static let removeLongPauses = "scribe.settings.removeLongPauses"
        static let keepRecordingFilesForDebugging = "scribe.settings.keepRecordingFilesForDebugging"
        static let transcriptionSpeakerCount = "scribe.settings.transcriptionSpeakerCount"
        static let meetingDetectionEnabled = "scribe.settings.meetingDetectionEnabled"
        static let stopRecordingWhenMeetingEnds = "scribe.settings.stopRecordingWhenMeetingEnds"
        static let disabledMeetingApplicationIDs = "scribe.settings.disabledMeetingApplicationIDs"
        static let meetingDomains = "scribe.settings.meetingDomains"
        static let useCalendarMeetingNames = "scribe.settings.useCalendarMeetingNames"
        static let dictationEnabled = "scribe.settings.dictation.enabled"
        static let dictationActivationKey = "scribe.settings.dictation.activationKey"
        static let dictationLeadingSpace = "scribe.settings.dictation.leadingSpace"
        static let dictationTrailingSpace = "scribe.settings.dictation.trailingSpace"
        static let dictationRestoreClipboard = "scribe.settings.dictation.restoreClipboard"
        static let dictationIndicatorPosition = "scribe.settings.dictation.indicatorPosition"
        static let dictationLivePreview = "scribe.settings.dictation.livePreview"
        static let dictationPlaySounds = "scribe.settings.dictation.playSounds"
        static let dictationSoundVolume = "scribe.settings.dictation.soundVolume"
        static let dictationLanguage = "scribe.settings.dictation.language"
        static let dictationKeepModelLoaded = "scribe.settings.dictation.keepModelLoaded"
        static let dictationIdleUnloadMinutes = "scribe.settings.dictation.idleUnloadMinutes"
        static let dictationDoubleTapMs = "scribe.settings.dictation.doubleTapMs"
        static let dictationHoldThresholdMs = "scribe.settings.dictation.holdThresholdMs"
        static let dictationMaxDictationMinutes = "scribe.settings.dictation.maxDictationMinutes"
        static let dictationSilenceAutoStop = "scribe.settings.dictation.silenceAutoStop"
        static let assistantEnabled = "scribe.settings.assistant.enabled"
        static let assistantActivationKey = "scribe.settings.assistant.activationKey"
        static let assistantsPane = "scribe.settings.assistant.pane"
        static let assistantAccountType = "scribe.settings.assistant.accountType"
        static let assistantChatGPTModel = "scribe.settings.assistant.chatGPTModel"
        static let assistantChatGPTModelName = "scribe.settings.assistant.chatGPTModelName"
        static let legacyAssistantAPIKeyModel = "scribe.settings.assistant.apiKeyModel"
        static let assistantAPIProvider = "scribe.settings.assistant.apiProvider"
        static let assistantAPIModels = "scribe.settings.assistant.apiModels"
        static let assistantCustomEndpointURL = "scribe.settings.assistant.customEndpointURL"
        static let assistantChatGPTPlan = "scribe.settings.assistant.chatGPTPlan"
        static let assistantChatGPTAccountLabel = "scribe.settings.assistant.chatGPTAccount"
        static let assistantUsesSelection = "scribe.settings.assistant.source.selection"
        static let assistantUsesCopiedText = "scribe.settings.assistant.source.copiedText"
        static let assistantUsesScreenText = "scribe.settings.assistant.source.screenText"
        static let assistantResultMode = "scribe.settings.assistant.resultMode"
        static let assistantSourceCharacterLimit = "scribe.settings.assistant.sourceCharacterLimit"
        static let assistantSystemPrompt = "scribe.settings.assistant.systemPrompt"
        static let agentFolderBookmarks = "scribe.settings.agentFolderBookmarks"
        static let firstRunSetupCompleted = "scribe.settings.firstRunSetupCompleted"
    }

    private let defaults: UserDefaults
    private let defaultRecordingsFolderURL: URL
    private let fileManager: FileManager
    private let loginItemManager: LoginItemManaging

    private func storeOptionalString(_ value: String?, forKey key: String) {
        if let value, !value.isEmpty {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    private func storeShortcut(_ shortcut: GlobalShortcut, forKey key: String) {
        guard let data = try? JSONEncoder().encode(shortcut) else { return }
        defaults.set(data, forKey: key)
    }

    private static func loadShortcut(from defaults: UserDefaults, key: String) -> GlobalShortcut? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(GlobalShortcut.self, from: data)
    }

    /// Resolves a stored list of folder bookmarks, keeping order and dropping
    /// the ones that no longer resolve. Refreshed bookmarks are written back so
    /// a folder that merely moved keeps working.
    private static func resolveBookmarks(from defaults: UserDefaults, key: String) -> [URL] {
        guard let bookmarks = defaults.array(forKey: key) as? [Data] else { return [] }
        var resolved: [URL] = []
        var kept: [Data] = []
        for bookmark in bookmarks {
            var isStale = false
            guard let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ).standardizedFileURL, !resolved.contains(url) else { continue }
            resolved.append(url)
            if isStale, let refreshed = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
                kept.append(refreshed)
            } else {
                kept.append(bookmark)
            }
        }
        if kept.count != bookmarks.count { defaults.set(kept, forKey: key) }
        return resolved
    }

    private static func resolveBookmark(from defaults: UserDefaults, fileManager: FileManager, key: String = Key.recordingsFolderBookmark) throws -> URL? {
        guard let bookmark = defaults.data(forKey: key) else { return nil }
        var isStale = false
        let url = try URL(
            resolvingBookmarkData: bookmark,
            options: [.withSecurityScope, .withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ).standardizedFileURL
        if isStale {
            let refreshedBookmark = try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            defaults.set(refreshedBookmark, forKey: key)
        }
        return url
    }
}

/// The two halves of the Assistants tab: the voice assistant, which sends the
/// person's own text out to a model, and the connector, which lets a model in
/// to read their transcripts.
public enum AssistantsPane: String, CaseIterable, Sendable {
    case voiceAssistant
    case transcriptAccess
}

/// Where the voice assistant sends its request.
public enum AssistantAccountType: String, CaseIterable, Sendable {
    /// The person's ChatGPT plan, through the Codex sign-in.
    case chatGPT
    /// The person's own API key with the provider in `assistantAPIProvider`,
    /// billed at that provider's API rates.
    case apiKey
    /// Apple's on-device foundation model: nothing leaves the Mac.
    case onDevice
    /// Apple's server model on Private Cloud Compute (macOS 27): no key, a
    /// per-person quota, and requests leave the Mac only for Apple's servers.
    case privateCloud
}

/// What happens to the assistant's answer.
public enum AssistantResultMode: String, CaseIterable, Sendable {
    /// Written where the cursor is, replacing a selection.
    case insert
    /// Left on the clipboard for the person to paste.
    case copyOnly
}

/// A settings-layer representation kept independent of the transcription
/// module so recording preferences never make capture depend on the worker.
public enum RecorderSpeakerCountPreference: Hashable, Sendable {
    case automatic
    case known(Int)

    init(persistedValue: Any?) {
        if let count = persistedValue as? Int, count > 0 {
            self = .known(count)
        } else {
            self = .automatic
        }
    }

    var persistedValue: Any {
        switch self {
        case .automatic: "automatic"
        case .known(let count): count
        }
    }
}

public enum ScribeSettingsError: LocalizedError, Equatable {
    case invalidBookmark(String)
    case cannotCreateBookmark(String)

    public var errorDescription: String? {
        switch self {
        case .invalidBookmark(let reason): "The saved recordings folder could not be opened: \(reason)"
        case .cannotCreateBookmark(let reason): "The recordings folder could not be saved: \(reason)"
        }
    }
}
