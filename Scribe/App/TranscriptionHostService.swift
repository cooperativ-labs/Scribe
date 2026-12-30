import AppKit
import Combine
import Foundation
import Platform
import Processing
import ScribeAppCore
import Speakers
import Transcription
import Vocabulary

/// The host's side of the transcription module contract.
///
/// The recorder never calls transcription directly and transcription never
/// calls the recorder: the two meet at the durable outbox and at the shared
/// `ProcessingScheduler`. This object is the only place that knows about both,
/// which is what keeps capture independent of whether transcription is running,
/// installed, or even reachable.
///
/// Everything it owns is durable. Jobs live in the transcript store, handoff
/// requests live in the outbox, and both survive a quit, so nothing here has to
/// be finished before the application may exit.
@MainActor
final class TranscriptionHostService {
    /// What the menu shows for transcription, kept separate from the recorder's
    /// own status because a queued transcription says nothing about capture.
    struct Status: Equatable {
        /// Queue and progress, replaced as jobs move.
        var lines: [String] = []
        /// The outcome of the last folder import, which survives the queue lines
        /// that follow it: "3 files could not be read" is the answer to what the
        /// person just did, and a queue count does not replace it.
        var lastImportSummary: String?
        var failure: String?
    }

    private(set) var status = Status()
    /// Non-nil once a transcript window has been opened; a single window and a
    /// single view model, so an edit made in it is the one that is saved.
    private(set) var reviewModel: TranscriptViewModel?
    private(set) var speakerLibraryModel: SpeakerLibraryViewModel?

    let storeDirectoryURL: URL

    private let coordinator: TranscriptionCoordinator
    private let store: TranscriptStore
    private let outbox: TranscriptionRequestOutbox
    private let settings: ScribeSettings
    private let importer: FolderImportService?
    /// The same content-based prober the folder importer uses, held on its
    /// own so a single dropped file is checked the way a folder's files are.
    private let prober: MediaProber?
    private let speakerStore: SpeakerProfileStore?
    private let modelProfileID: String
    /// Recording priority is enforced through this contract, so its absence
    /// disables running rather than silently removing the priority.
    private let hasScheduler: Bool
    /// Reported once at construction and shown in the window rather than thrown:
    /// a missing helper must not stop a person from reading transcripts that
    /// were produced before it went missing.
    private let workerUnavailableReason: String?

    /// Set by the environment so the review window's Vocabulary button can send
    /// someone to Settings. A property rather than an initializer argument
    /// because the environment is not fully formed when this service is built.
    var openVocabularySettings: (@MainActor () -> Void)?

    /// Hands a reviewed transcript to a coding agent through Latch. Set by the
    /// environment for the same reason, and absent in a build with no agent
    /// host, which hides the action rather than offering a dead end.
    var agentDispatcher: (any TranscriptAgentDispatching)? {
        didSet { sendRunner?.dispatcher = agentDispatcher }
    }

    /// Shows a meeting's row in the Transcripts window, for a notification
    /// the person clicked. Set by the environment, which owns the window.
    var revealMeeting: (@MainActor (_ draftID: UUID) -> Void)?

    /// Fires "Send after processing" when a meeting's transcript is ready.
    /// Owned here, not by the window: a queued send fires with the window
    /// closed and is picked up again after a relaunch.
    private(set) var sendRunner: QueuedHandoffRunner?
    private var sendNotifications: QueuedHandoffNotifications?

    /// Publishes a finished recorder session to the transcription outbox,
    /// with its draft ID. Set by the environment, which owns the handoff
    /// policy; returns a failure message, or nil once the request is on file.
    var publishFinishedRecording: (@MainActor (_ sessionDirectory: URL, _ draftID: UUID?) async -> String?)?

    /// The recording time a meeting note written now gets for a recorder
    /// session: the capture clock less the Paste Timestamp offset, nil unless
    /// that session is capturing audio. Set by the environment, which owns
    /// the recorder.
    /// Drives the recorder from the transcript header's controls.
    var recordingControl: (@MainActor (RecordingControlAction) -> Void)? {
        didSet { reviewModel?.recordingControl = recordingControl }
    }

    var noteClock: (@MainActor (_ sessionID: UUID) -> Int?)? {
        didSet { drafts?.captureClock = noteClock }
    }

    private var modelObservation: AnyCancellable?
    private var eventTask: Task<Void, Never>?
    private var statusDidChange: (@MainActor (Status) -> Void)?

    /// Meeting drafts: one per recording, from capture start to long after
    /// its transcript exists. Opened asynchronously because the draft store
    /// is an actor; `drafts` is nil only until that finishes.
    private let draftStore: MeetingDraftStore
    private var draftsTask: Task<MeetingDraftLifecycle, Never>?
    private(set) var drafts: MeetingDraftLifecycle?
    /// Drafts' capture and job events run one after another, so a stop can
    /// never be applied before the start it follows, and termination can
    /// wait for everything already reported.
    private var draftChain: Task<Void, Never>?
    /// The durable facts the last reconciliation read, reused to describe rows.
    private var reviewSessions: [UUID: RecorderSessionEvidence] = [:]
    private var reviewPendingRequests: [TranscriptionRequest] = []
    private var reviewRefreshScheduled = false

    init(
        settings: ScribeSettings,
        scheduler: (any ProcessingScheduler)?,
        storeDirectoryURL: URL = TranscriptStore.defaultStoreDirectoryURL(),
        modelProfileID: String = MeetingAttributionPolicy.selectedProfile(),
        vocabularyStore: VocabularyStore? = try? VocabularyStore.openApplicationSupportLibrary()
    ) throws {
        self.settings = settings
        self.storeDirectoryURL = storeDirectoryURL
        self.modelProfileID = modelProfileID
        hasScheduler = scheduler != nil
        store = TranscriptStore(storeDirectoryURL: storeDirectoryURL)
        outbox = .inRecordingsDirectory(storeDirectoryURL)
        speakerStore = try? SpeakerProfileStore.openApplicationSupportLibrary()

        let assembly = TranscriptAssemblyStageRunner(speakerLibrary: speakerStore)
        let stageRunner: any TranscriptionStageRunning
        do {
            stageRunner = WorkerStageRunner(
                configuration: .init(installation: try WorkerLocator.locate()),
                hostStageRunner: assembly,
                installationProvider: { @MainActor [settings] in
                    let located = try WorkerLocator.locate()
                    return WorkerInstallation(
                        executableURL: located.executableURL,
                        manifestURL: located.manifestURL,
                        modelsDirectoryURL: settings.modelsFolderURL
                    )
                },
                sourceEnergyPreparation: { job in
                    let destination = job.runDirectoryURL.appendingPathComponent(TranscriptRunArtifact.sourceEnergy)
                    guard !FileManager.default.fileExists(atPath: destination.path),
                          let session = job.request.recorderSessionDirectory else { return }
                    let manifestURL = session.appendingPathComponent("metadata.json")
                    guard let data = try? Data(contentsOf: manifestURL),
                          let manifest = try? RecorderSessionManifestCodec.decode(data),
                          manifest.tracks.finalTrack?.checksum == job.sourceFingerprint else { return }
                    if let timeline = try SourceEnergyPreparation.timeline(sessionDirectory: session) {
                        try SourceEnergyCheckpoint.write(timeline, in: job.runDirectoryURL)
                    }
                }
            )
            workerUnavailableReason = nil
        } catch {
            // The host stages still run, so a job reaches the helper's first
            // stage and fails there with the locator's own reason attached.
            stageRunner = UnavailableWorkerStageRunner(reason: error.localizedDescription, hostStageRunner: assembly)
            workerUnavailableReason = error.localizedDescription
        }

        coordinator = try TranscriptionCoordinator(
            configuration: .init(transcriptStoreURL: storeDirectoryURL, removePreparedAudioOnCompletion: true),
            scheduler: scheduler,
            stageRunner: stageRunner,
            canStartJob: { @MainActor [settings] in settings.modelInstaller.state == .installed },
            // Read at enqueue time, not held: the list a job runs with is the
            // one in force when it was queued, including edits an agent made
            // through `scribe-vocab` a moment earlier.
            vocabularySnapshot: { [vocabularyStore] in
                guard let vocabularyStore else { return .init(revision: nil, terms: []) }
                return try vocabularyStore.load().snapshot
            }
        )
        prober = (try? MediaToolLocator.ffprobe()).map { MediaProber(ffprobeURL: $0) }
        importer = prober.map { FolderImportService(prober: $0) }
        draftStore = MeetingDraftStore()
        let draftStore = draftStore
        let transcriptStore = store
        draftsTask = Task { @MainActor in
            await MeetingDraftLifecycle(store: draftStore, transcriptStore: transcriptStore, preferences: TranscriptAgentPreferences())
        }
    }

    deinit { eventTask?.cancel() }

    /// Starts consuming durable work: jobs interrupted by a previous launch, and
    /// handoff requests the recorder wrote while transcription was not running.
    func start(statusDidChange: @escaping @MainActor (Status) -> Void) {
        self.statusDidChange = statusDidChange
        if let workerUnavailableReason {
            status.failure = "Transcription is unavailable: \(workerUnavailableReason)"
            publishStatus()
        }
        modelObservation = settings.modelInstaller.$state.sink { [weak self] state in
            guard state == .installed else { return }
            Task { @MainActor [weak self] in
                if self?.workerUnavailableReason == nil {
                    self?.status.failure = nil
                    self?.publishStatus()
                }
                await self?.runPending()
            }
        }
        observeJobEvents()
        // Decoding every transcript and its speaker reconciliation takes over
        // a second for a few dozen meetings; done here, off the main thread,
        // the Transcripts window's first open and later reloads reuse it.
        let store = store
        Task.detached(priority: .utility) { store.prepareReviewCaches() }
        Task { [weak self] in
            guard let self else { return }
            await self.openDrafts()
            _ = try? await self.coordinator.recoverPendingJobs()
            await self.consumeHandoffRequests()
            await self.reconcileDrafts(isLaunch: true)
            await self.runPending()
        }
    }

    // MARK: - Meeting drafts

    private func openDrafts() async {
        guard drafts == nil, let lifecycle = await draftsTask?.value else { return }
        lifecycle.didChange = { [weak self] in self?.scheduleReviewRefresh() }
        lifecycle.summarize = { [weak self, weak lifecycle] draft, saveState in
            MeetingDraftReviewMerger.summary(
                for: draft,
                saveState: saveState,
                run: nil,
                environment: self?.reviewEnvironment(live: lifecycle?.liveCapture) ?? .init()
            )
        }
        lifecycle.publishHandoff = { [weak self] directory, draftID in
            guard let self else { return "Transcription is not available right now." }
            return await self.publish(sessionDirectory: directory, draftID: draftID)
        }
        lifecycle.sessionDirectory = { [weak self] sessionID in
            self?.reviewSessions[sessionID]?.directoryURL
        }
        lifecycle.captureClock = noteClock
        drafts = lifecycle
        openSendRunner(lifecycle)
        let unreadable = await draftStore.unreadableFiles
        if !unreadable.isEmpty {
            report(failure: "\(unreadable.count) meeting draft\(unreadable.count == 1 ? "" : "s") could not be read and \(unreadable.count == 1 ? "was" : "were") left in place.")
        }
    }

    private func openSendRunner(_ lifecycle: MeetingDraftLifecycle) {
        let notifications = QueuedHandoffNotifications()
        let runner = QueuedHandoffRunner(
            lifecycle: lifecycle,
            dispatcher: agentDispatcher,
            preferences: TranscriptAgentPreferences(),
            notifier: notifications,
            isCaptureActive: { [weak lifecycle] in lifecycle?.liveCapture != nil }
        )
        let store = store
        runner.currentRuns = { store.runs() }
        runner.agentNames = Self.agentNames
        notifications.confirm = { [weak self] draftID, operationID in
            await self?.sendRunner?.confirmSend(draftID: draftID, operationID: operationID, interactive: false)
        }
        notifications.cancel = { [weak self] draftID, operationID in
            _ = await self?.sendRunner?.cancelSend(draftID: draftID, operationID: operationID)
        }
        notifications.openSession = { [weak self] sessionID in
            _ = await self?.agentDispatcher?.openSession(id: sessionID)
        }
        notifications.showMeeting = { [weak self] draftID in self?.revealMeeting?(draftID) }
        sendNotifications = notifications
        sendRunner = runner
    }

    private static let agentNames = Dictionary(
        AgentToolLocator.catalog.map { ($0.id, $0.displayName) },
        uniquingKeysWith: { first, _ in first }
    )

    /// Runs one draft step after every earlier one.
    private func enqueueDraftWork(_ work: @escaping @MainActor (MeetingDraftLifecycle) async -> Void) {
        let previous = draftChain
        draftChain = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if self.drafts == nil { await self.openDrafts() }
            guard let drafts = self.drafts else { return }
            await work(drafts)
        }
    }

    /// Capture became active for a session: its placeholder row appears now.
    func draftCaptureStarted(sessionID: UUID, startedAt: Date, title: String?, sessionName: String) {
        // Read now: a later change in Settings is for later recordings.
        let exactSpeakerCount: Int? = if case .known(let count) = speakerCount { count } else { nil }
        enqueueDraftWork { drafts in
            await drafts.captureStarted(
                sessionID: sessionID,
                startedAt: startedAt,
                title: title,
                sessionName: sessionName,
                exactSpeakerCount: exactSpeakerCount
            )
        }
    }

    /// Resolves a new recording's calendar defaults on their own task, so a
    /// slow calendar holds up neither capture nor Stop. Only applying the
    /// result waits its turn behind the draft's opening; a recording that has
    /// ended by then ignores it.
    func fillSpeakerDefaults(
        sessionID: UUID,
        resolve: @escaping @MainActor (
            _ profileIDsForAddresses: @escaping @Sendable (Set<String>) async throws -> [String: Set<UUID>]
        ) async -> MeetingCalendarDefaults
    ) {
        let speakerStore = speakerStore
        Task { [weak self] in
            let defaults = await resolve { try await speakerStore?.profileIDs(forAddressKeys: $0) ?? [:] }
            self?.enqueueDraftWork { $0.applyCalendarDefaults(sessionID: sessionID, defaults) }
        }
    }

    func draftPauseChanged(sessionID: UUID, isPaused: Bool) {
        enqueueDraftWork { drafts in drafts.capturePaused(isPaused, sessionID: sessionID) }
    }

    func draftCaptureStopped(sessionID: UUID, reason: MeetingStopReason) {
        enqueueDraftWork { [weak self] drafts in
            await drafts.captureStopped(sessionID: sessionID, reason: reason)
            await self?.reconcileDrafts(isLaunch: false)
        }
    }

    func draftCaptureFailed(sessionID: UUID, message: String) {
        enqueueDraftWork { drafts in await drafts.captureFailed(sessionID: sessionID, message: message) }
    }

    /// The draft for a recorder session, flushed so the handoff and the draft
    /// agree on disk. Nil for sessions recorded before drafts existed.
    func draftIDForHandoff(sessionDirectory: URL) async -> UUID? {
        await draftChain?.value
        if drafts == nil { await openDrafts() }
        guard let drafts, let sessionID = FinalRecordingHandoff.sessionID(forSessionAt: sessionDirectory),
              let draftID = drafts.draftID(forSession: sessionID) else { return nil }
        await drafts.flush(draftID: draftID)
        return draftID
    }

    /// The draft of a recording being captured, once the capture-start work
    /// queued ahead of this has made it. For the Meeting Notes entry points,
    /// which name the recording by its session.
    func draftID(forSession sessionID: UUID) async -> UUID? {
        await draftChain?.value
        if drafts == nil { await openDrafts() }
        return drafts?.draftID(forSession: sessionID)
    }

    /// Background processing changed a session's state (cleanup finished or
    /// failed, or a handoff was refused): re-derive the drafts' rows.
    func recordingProcessingDidChange() {
        enqueueDraftWork { [weak self] _ in await self?.reconcileDrafts(isLaunch: false) }
    }

    /// Writes every pending draft edit, waiting for capture and job events
    /// already reported. Bounded, so a stuck disk cannot hold up quitting.
    func flushDraftsForTermination(then completion: @escaping @MainActor () -> Void) {
        let chain = draftChain
        let store = draftStore
        // A task group would wait for the flush even after the timeout wins.
        var didFinish = false
        let finish: @MainActor () -> Void = {
            guard !didFinish else { return }
            didFinish = true
            completion()
        }
        let timeout = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                return
            }
            finish()
        }
        Task { @MainActor [weak self] in
            await chain?.value
            // The lifecycle first: an edit made a moment ago may not have
            // reached the store yet.
            await self?.drafts?.flushAll()
            await store.flushAll()
            timeout.cancel()
            finish()
        }
    }

    /// Joins session manifests, outbox requests, job records and drafts, and
    /// repairs whatever a missed event or a crash left out of step.
    func reconcileDrafts(isLaunch: Bool) async {
        if drafts == nil { await openDrafts() }
        guard let drafts else { return }
        reviewSessions = RecorderSessionEvidence.scan(recordingsDirectory: storeDirectoryURL)
        reviewPendingRequests = (try? await outbox.pendingRequests()) ?? []
        await drafts.reconcile(
            sessions: reviewSessions,
            pendingRequests: reviewPendingRequests,
            runs: store.runs(),
            autoTranscribe: settings.transcribeWhenFinalRecordingIsReady,
            isLaunch: isLaunch
        )
        // Read again: reconciliation may have renamed transcripts and
        // attached notes, which is what a queued send waits for.
        await sendRunner?.reconcile(runs: store.runs())
        await refreshReview()
    }

    private func publish(sessionDirectory: URL, draftID: UUID) async -> String? {
        guard let publishFinishedRecording else { return "Transcription is not available right now." }
        let failure = await publishFinishedRecording(sessionDirectory, draftID)
        if failure == nil {
            await consumeHandoffRequests()
            Task { [weak self] in await self?.runPending() }
        }
        return failure
    }

    private func reviewEnvironment(live: LiveCaptureState?) -> MeetingDraftReviewMerger.Environment {
        MeetingDraftReviewMerger.Environment(
            live: live,
            sessions: reviewSessions,
            pendingRequests: reviewPendingRequests,
            autoTranscribe: settings.transcribeWhenFinalRecordingIsReady,
            transcriptionBlockedReason: transcriptionBlockedReason,
            noteCounts: drafts?.noteCounts ?? [:],
            agentNames: Self.agentNames
        )
    }

    private var transcriptionBlockedReason: String? {
        if workerUnavailableReason != nil { return "Transcription unavailable" }
        if !hasScheduler { return "Transcription paused" }
        if settings.modelInstaller.state != .installed { return "Waiting for model setup" }
        return nil
    }

    /// Coalesces the bursts of changes a reconciliation makes into one reload.
    private func scheduleReviewRefresh() {
        guard !reviewRefreshScheduled else { return }
        reviewRefreshScheduled = true
        Task { [weak self] in
            await Task.yield()
            self?.reviewRefreshScheduled = false
            await self?.refreshReview()
        }
    }

    /// The title a rerun should carry: the person's title for the meeting,
    /// else the reviewed transcript's.
    private func effectiveTitle(for run: StoredTranscriptRun) -> String? {
        if let draftID = run.job.draftID, let title = drafts?.drafts[draftID]?.title { return title }
        return run.transcript?.title
    }

    // MARK: - Producer handoff

    /// Claims every request the recorder has published and queues it.
    ///
    /// A request is claimed only after its job is durably recorded, so a crash
    /// between the two leaves the request in the outbox to be queued again
    /// rather than losing the meeting. Requeueing the same source is harmless:
    /// the fingerprint identifies it as a repeat import.
    func consumeHandoffRequests() async {
        do {
            let consumer = TranscriptionHandoffConsumer(source: outbox) { @MainActor [weak self] request, job in
                // Bound before the recorder's files go: the job record carries
                // the draft ID either way, so a crash here is repaired by
                // reconciliation rather than lost.
                await self?.drafts?.jobQueued(job)
                self?.retireRecorderSession(afterQueuing: request, job: job)
            }
            let outcome = try await consumer.drain(into: coordinator)
            guard !outcome.isEmpty else { return }
            if let first = outcome.failures.first {
                report(failure: "A finished recording could not be queued for transcription: \(first.message)")
            }
            await refreshReview()
        } catch {
            report(failure: "The transcription handoff could not be read: \(error.localizedDescription)")
        }
    }

    /// Retires raw tracks after the job and any source-energy evidence are
    /// durable. The meeting folder itself stays: it is the library entry.
    private func retireRecorderSession(afterQueuing request: TranscriptionRequest, job: TranscriptionJob) {
        guard !settings.keepRecordingFilesForDebugging,
              let sessionDirectory = request.recorderSessionDirectory
        else { return }

        do {
            let energyURL = job.runDirectoryURL.appendingPathComponent(TranscriptRunArtifact.sourceEnergy)
            if request.microphoneSpeakerPrior == true,
               !FileManager.default.fileExists(atPath: energyURL.path),
               let timeline = try SourceEnergyPreparation.timeline(sessionDirectory: sessionDirectory) {
                try SourceEnergyCheckpoint.write(timeline, in: job.runDirectoryURL)
            }
            if let provenance = request.provenance,
               provenance.producerID == TranscriptionProvenance.recorderProducerID,
               RecorderMeetingDirectory.contains(sessionDirectory, sessionID: provenance.sessionID, in: storeDirectoryURL) {
                try RecorderMeetingDirectory.removeCaptureAudio(in: sessionDirectory)
            }
        } catch {
            report(failure: "The recording was queued for transcription, but its component files could not be removed: \(error.localizedDescription)")
        }
    }

    /// Called when a recorder session finishes publishing its final file.
    ///
    /// Draining and running happen on their own task. The caller is the
    /// recorder's queue-event loop, and it must stay free to report the next
    /// recording rather than waiting out a transcription run.
    func recordingWasPublished() {
        guard settings.transcribeWhenFinalRecordingIsReady else { return }
        Task { [weak self] in
            await self?.consumeHandoffRequests()
            await self?.runPending()
        }
    }

    // MARK: - Folder import

    /// What importing one folder did: the scan, how many of its files were
    /// queued, and the files the queue refused.
    private struct FolderImport {
        let scan: FolderImportResult
        var queuedCount = 0
        var refusals: [TranscriptImportOutcome.Refusal] = []
    }

    /// Queues one imported file with the settings every import shares. Returns
    /// why it could not be queued, or nil once it is.
    private func enqueueImport(
        of sourceURL: URL,
        named name: String,
        recorderSessionDirectory: URL? = nil,
        provenance: TranscriptionProvenance? = nil
    ) async -> String? {
        do {
            _ = try await coordinator.enqueue(TranscriptionRequest(
                sourceURL: sourceURL,
                speakerCount: speakerCount,
                microphoneSpeakerPrior: settings.microphoneSpeakerPrior,
                recorderSessionDirectory: recorderSessionDirectory,
                modelProfileID: modelProfileID,
                provenance: provenance
            ))
            return nil
        } catch {
            return "\(name) could not be queued: \(error.localizedDescription)"
        }
    }

    /// Runs the shipping folder importer over a dropped folder and queues the
    /// files it preselected. Files it refused keep their per-file reason and are
    /// reported without stopping the rest of the folder.
    ///
    /// Nil when the folder could not be read, with the reason in
    /// `status.failure`. The caller has already refused anything inside the
    /// transcript store, and the importer skips the store when it is nested in
    /// `rootURL`, so a session imported here is always a copy to snapshot:
    /// naming the recorder as its producer never lets the coordinator or the
    /// store adopt, or clean up, the person's own folder.
    private func importFolder(at rootURL: URL, includeSubfolders: Bool = false) async -> FolderImport? {
        guard let importer else {
            report(failure: "The bundled media prober is unavailable, so folders cannot be imported.")
            return nil
        }
        let configuration = ImportConfiguration(modelProfileID: modelProfileID, speakerCount: speakerCount, microphoneSpeakerPrior: settings.microphoneSpeakerPrior)
        let options = FolderImportOptions(
            configuration: configuration,
            includeSubfolders: includeSubfolders,
            transcriptStoreDirectory: storeDirectoryURL
        )
        let result: FolderImportResult
        do {
            result = try importer.scan(rootURL, options: options)
        } catch {
            report(failure: "That folder could not be read: \(error.localizedDescription)")
            return nil
        }

        // A recognized recorder session names itself; anything else is an
        // ordinary local file and carries no producer, which is the point of the
        // module accepting any source.
        let sessionIDsByDirectory = Dictionary(
            result.recorderSessions.compactMap { session in
                session.sessionID.map { (session.directoryURL.standardizedFileURL, $0) }
            },
            uniquingKeysWith: { first, _ in first }
        )

        var folder = FolderImport(scan: result)
        for file in result.preselectedFiles where file.isImportable {
            let sessionID = file.recorderSessionDirectoryURL
                .flatMap { sessionIDsByDirectory[$0.standardizedFileURL] }
            if let message = await enqueueImport(
                of: file.url,
                named: file.relativePath,
                recorderSessionDirectory: file.recorderSessionDirectoryURL,
                provenance: sessionID.map {
                    TranscriptionProvenance(producerID: TranscriptionProvenance.recorderProducerID, sessionID: $0)
                }
            ) {
                report(failure: message)
                folder.refusals.append(.init(url: file.url, message: message))
            } else {
                folder.queuedCount += 1
            }
        }

        publishStatus()
        await refreshReview()
        // The import is finished once the files are queued; running them is the
        // coordinator's business and the scheduler's to time.
        Task { [weak self] in await self?.runPending() }
        return folder
    }

    // MARK: - Dropped files

    /// Queues files a person dropped on the transcript window.
    ///
    /// A dropped folder goes through the folder importer, so a recorder session
    /// dropped whole is recognized and its tracks are not transcribed three
    /// times. A dropped file is probed by content, the way the folder importer
    /// probes its files, and refused with the prober's reason when it is not
    /// media: a text file dropped by mistake must say so rather than fail
    /// later inside the helper. Every item is reported on its own, so one bad
    /// drop does not stop the good ones beside it.
    func importDroppedFiles(at urls: [URL]) async -> TranscriptImportOutcome {
        var queued = 0
        var refusals: [TranscriptImportOutcome.Refusal] = []
        let store = storeDirectoryURL.resolvingSymlinksInPath().standardizedFileURL

        for url in urls {
            let granted = url.startAccessingSecurityScopedResource()
            defer { if granted { url.stopAccessingSecurityScopedResource() } }
            let resolved = MediaSourceURL.resolvedFileURL(for: url)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: MediaSourceURL.filesystemPath(for: resolved), isDirectory: &isDirectory) else {
                refusals.append(.init(url: url, message: "\(url.lastPathComponent) no longer exists."))
                continue
            }
            if resolved.pathComponents.starts(with: store.pathComponents) {
                refusals.append(.init(url: url, message: "\(url.lastPathComponent) is inside the transcript store, which holds Scribe's own output."))
                continue
            }
            if isDirectory.boolValue {
                guard let folder = await importFolder(at: resolved) else {
                    refusals.append(.init(url: url, message: status.failure ?? "\(url.lastPathComponent) could not be read."))
                    continue
                }
                queued += folder.queuedCount
                refusals += folder.refusals
                for file in folder.scan.failedFiles {
                    refusals.append(.init(url: file.url, message: "\(file.relativePath): \(file.failure?.message ?? "could not be read")"))
                }
                continue
            }

            guard let prober else {
                refusals.append(.init(url: url, message: "The bundled media prober is unavailable, so \(url.lastPathComponent) cannot be checked."))
                continue
            }
            do {
                _ = try prober.probe(resolved)
            } catch let error as MediaProbeError {
                refusals.append(.init(url: url, message: "\(url.lastPathComponent): \(ImportFileFailure(error).message)"))
                continue
            } catch {
                refusals.append(.init(url: url, message: "\(url.lastPathComponent) could not be inspected: \(error.localizedDescription)"))
                continue
            }
            if let message = await enqueueImport(of: resolved, named: url.lastPathComponent) {
                refusals.append(.init(url: url, message: message))
            } else {
                queued += 1
            }
        }

        let outcome = TranscriptImportOutcome(queuedCount: queued, refusals: refusals)
        status.lastImportSummary = outcome.summary
        publishStatus()
        await refreshReview()
        if queued > 0 { Task { [weak self] in await self?.runPending() } }
        return outcome
    }

    // MARK: - Review

    /// Builds the window's view model on first open and refreshes it afterwards.
    func makeOrRefreshReviewModel() -> TranscriptViewModel {
        if let reviewModel {
            reviewModel.reload(files: reviewFiles())
            return reviewModel
        }
        Task { [weak self] in await self?.reconcileDrafts(isLaunch: false) }
        let model = TranscriptViewModel(
            files: reviewFiles(),
            playback: AVFoundationTranscriptPlayback(),
            directory: speakerDirectory(),
            revisionStore: TranscriptStoreRevisionWriter(store: store),
            fileDeleter: TranscriptStoreFileDeleter(store: store),
            recordingCombiner: TranscriptStoreRecordingCombiner(store: store),
            fileImporter: DroppedFileImporter(host: self),
            pastedTranscriptImporter: StoredPastedTranscriptImporter(store: store),
            reprocessor: TranscriptReprocessor(host: self),
            retranscriber: TranscriptRetranscriber(host: self),
            agentDispatcher: agentDispatcher,
            openVocabularySettings: openVocabularySettings,
            draftEditor: self,
            sendController: self
        )
        model.recordingControl = recordingControl
        reviewModel = model
        return model
    }

    /// The Speakers view needs the local library; without it the menu hides the
    /// entry rather than opening a window that can show nothing.
    var speakersAreAvailable: Bool { speakerStore != nil }

    func makeOrRefreshSpeakerLibraryModel() -> SpeakerLibraryViewModel? {
        guard let speakerStore else { return nil }
        if let speakerLibraryModel { return speakerLibraryModel }
        let model = SpeakerLibraryViewModel(store: speakerStore)
        speakerLibraryModel = model
        return model
    }

    /// Drafts and stored runs merged into one list: each recording made in
    /// Scribe is one row keyed by its draft, and the live recording is first.
    private func reviewFiles() -> [TranscriptReviewFile] {
        guard let drafts else { return store.latestRunPerSource().map(TranscriptReviewFile.init) }
        return MeetingDraftReviewMerger.files(
            drafts: drafts.allDrafts,
            saveStates: drafts.saveStates,
            runs: store.runs(),
            environment: reviewEnvironment(live: drafts.liveCapture)
        )
    }

    private var speakerCount: TranscriptionSpeakerCount {
        settings.transcriptionSpeakerCount.transcriptionSpeakerCount
    }

    private func refreshReview() async {
        reviewModel?.reload(files: reviewFiles())
    }

    func reprocessTranscript(fileID: TranscriptReviewFile.ID, speakerCount: TranscriptionSpeakerCount) async -> TranscriptReprocessingOutcome {
        guard let previous = reviewedRun(fileID: fileID) else {
            return TranscriptReprocessingOutcome(message: "The original transcription run could not be found.", isFailure: true)
        }
        do {
            let job = try await coordinator.reprocess(
                previous.job,
                speakerCount: speakerCount,
                microphoneSpeakerPrior: settings.microphoneSpeakerPrior,
                title: effectiveTitle(for: previous)
            )
            await refreshAndRunPending()
            return TranscriptReprocessingOutcome(
                message: "Queued a new run with \(speakerCount.phrase). This transcript and its edits were kept.",
                isFailure: false,
                queuedRunID: job.runID.uuidString
            )
        } catch {
            return TranscriptReprocessingOutcome(message: "Could not queue reprocessing: \(error.localizedDescription)", isFailure: true)
        }
    }

    /// Re-runs recognition and diarization from the retained source using the
    /// models configured for new imports. The speaker-count setting applies
    /// only when no count was chosen for the meeting.
    func retranscribeTranscript(fileID: TranscriptReviewFile.ID) async -> TranscriptReprocessingOutcome {
        guard let previous = reviewedRun(fileID: fileID) else {
            return TranscriptReprocessingOutcome(message: "The original transcription run could not be found.", isFailure: true)
        }
        do {
            _ = try await coordinator.retranscribe(
                previous.job,
                modelProfileID: modelProfileID,
                speakerCount: speakerCount,
                microphoneSpeakerPrior: settings.microphoneSpeakerPrior,
                title: effectiveTitle(for: previous)
            )
            await refreshAndRunPending()
            return TranscriptReprocessingOutcome(
                message: "Queued a new transcription with the current models. This transcript and its edits were kept.",
                isFailure: false
            )
        } catch {
            return TranscriptReprocessingOutcome(message: "Could not queue retranscription: \(error.localizedDescription)", isFailure: true)
        }
    }

    private func reviewedRun(fileID: TranscriptReviewFile.ID) -> StoredTranscriptRun? {
        UUID(uuidString: fileID).flatMap { store.run(withRunID: $0) }
    }

    private func refreshAndRunPending() async {
        await refreshReview()
        Task { [weak self] in await self?.runPending() }
    }

    private func speakerDirectory() -> (any TranscriptSpeakerDirectory)? {
        guard let speakerStore else { return nil }
        do {
            let located = try WorkerLocator.locate()
            let installation = WorkerInstallation(
                executableURL: located.executableURL,
                manifestURL: located.manifestURL,
                modelsDirectoryURL: settings.modelsFolderURL
            )
            return SpeakerLibraryTranscriptDirectory(
                store: speakerStore,
                extractor: WorkerSpeakerEmbeddingExtractor(installation: installation)
            )
        } catch {
            return SpeakerLibraryTranscriptDirectory(
                store: speakerStore,
                extractor: UnavailableEmbeddingExtractor(reason: error.localizedDescription)
            )
        }
    }

    // MARK: - Running

    /// Asks the coordinator to drain its queue. The scheduler, not this call,
    /// decides whether anything actually starts: a job offered while capture is
    /// active is deferred and stays queued.
    ///
    /// With no scheduler there is nothing to enforce recording priority, so
    /// nothing runs. Jobs stay queued and durable, and review and export keep
    /// working on transcripts that already exist; competing with a recording for
    /// the machine would be the worse failure.
    func runPending() async {
        guard hasScheduler else {
            report(failure: "Transcription is paused: the processing scheduler is unavailable, and recording must keep priority.")
            return
        }
        guard settings.modelInstaller.state == .installed else {
            report(failure: "Transcription is waiting for model setup. Open Settings and install Parakeet v3 in the Models folder.")
            return
        }
        await coordinator.runPending()
    }

    private func observeJobEvents() {
        eventTask = Task { [weak self] in
            guard let self else { return }
            let events = await coordinator.events()
            for await event in events {
                await self.handle(event)
            }
        }
    }

    private func handle(_ event: TranscriptionCoordinator.Event) async {
        switch event {
        case .queued(let job):
            await drafts?.jobQueued(job)
            await updateQueueStatus()
        case let .stageStarted(job):
            status.lines = ["Transcribing \(job.request.sourceURL.lastPathComponent) — \(job.state.rawValue)"]
            publishStatus()
            reviewModel?.applyReprocessProgress(runID: job.runID.uuidString, stage: job.state)
        case let .checkpointCompleted(job, stage):
            reviewModel?.applyReprocessCheckpoint(runID: job.runID.uuidString, stage: stage)
        case .completed(let job):
            reviewModel?.finishReprocess(runID: job.runID.uuidString, success: true)
            await updateQueueStatus()
            // Terminal state is read back from the job record and transcript;
            // the event only makes the attach happen now rather than later.
            await reconcileDrafts(isLaunch: false)
        case .cancelled(let job):
            reviewModel?.finishReprocess(
                runID: job.runID.uuidString,
                success: false,
                message: "Re-transcription was cancelled."
            )
            await updateQueueStatus()
            await reconcileDrafts(isLaunch: false)
        case let .failed(job, diagnostic):
            report(failure: "Transcription of \(job.request.sourceURL.lastPathComponent) failed: \(diagnostic.message)")
            reviewModel?.finishReprocess(
                runID: job.runID.uuidString,
                success: false,
                message: diagnostic.message
            )
            await reconcileDrafts(isLaunch: false)
        case let .suspended(job):
            // Recording has priority; saying so is more useful than a job that
            // silently stops making progress.
            status.lines = ["Transcription of \(job.request.sourceURL.lastPathComponent) paused while recording"]
            publishStatus()
            reviewModel?.applyReprocessProgress(runID: job.runID.uuidString, stage: job.state)
        }
    }

    private func updateQueueStatus() async {
        let pending = await coordinator.pendingJobs().count
        status.lines = pending == 0 ? [] : ["\(pending) recording\(pending == 1 ? "" : "s") waiting to be transcribed"]
        publishStatus()
    }

    private func report(failure: String) {
        status.failure = failure
        publishStatus()
    }

    private func publishStatus() {
        statusDidChange?(status)
    }
}

extension TranscriptionHostService: MeetingDraftEditing {
    func setTitle(draftID: UUID, title: String?, basedOnRevision: Int, previousTitle: String?) async throws -> MeetingDraftSummary? {
        if drafts == nil { await openDrafts() }
        guard let drafts else { throw MeetingDraftLifecycle.LifecycleError.unknownDraft }
        let summary = try await drafts.setTitle(draftID: draftID, title: title, basedOnRevision: basedOnRevision, previousTitle: previousTitle)
        // A finished meeting's transcript takes the name too.
        await reconcileDrafts(isLaunch: false)
        return summary
    }

    func retrySave(draftID: UUID) async -> MeetingDraftSummary? {
        let summary = await drafts?.retrySave(draftID: draftID)
        // A notes attachment that failed is retried by reconciliation.
        await reconcileDrafts(isLaunch: false)
        return drafts?.summary(for: draftID) ?? summary
    }

    func deleteDraft(draftID: UUID) async throws {
        // A send already handed to Latch records its outcome first; an
        // unclaimed one goes with the draft.
        await sendRunner?.waitForInFlight(draftID: draftID)
        try await drafts?.deleteDraft(draftID: draftID)
    }

    func transcribeNow(draftID: UUID) async -> String? {
        guard let drafts else { return "Transcription is not available right now." }
        reviewSessions = RecorderSessionEvidence.scan(recordingsDirectory: storeDirectoryURL)
        let failure = await drafts.transcribeNow(draftID: draftID)
        await reconcileDrafts(isLaunch: false)
        return failure
    }

    func notes(draftID: UUID) -> MeetingNotesContent {
        drafts?.notes(draftID: draftID) ?? .unavailable("Meeting notes are not available yet.")
    }

    func exportNotes(draftID: UUID) -> Result<[TranscriptExportNote], MeetingNotesExportError> {
        drafts?.exportNotes(draftID: draftID) ?? .failure(MeetingNotesExportError(message: "Meeting notes are not available yet."))
    }

    func setNotes(draftID: UUID, notes: [MeetingNote]) {
        drafts?.setNotes(draftID: draftID, notes: notes)
    }

    func flushNotes(draftID: UUID) async {
        await drafts?.flushNotes(draftID: draftID)
    }

    func noteClock(draftID: UUID) -> Int? {
        drafts?.noteClock(draftID: draftID)
    }

    func hasUnsavedEdits(draftID: UUID) -> Bool {
        drafts?.hasUnsavedEdits(draftID: draftID) ?? false
    }

    func prepareForCombine(draftIDs: [UUID]) async -> String? {
        guard let drafts else { return nil }
        // Attach any finished meeting whose notes are still in its draft.
        await reconcileDrafts(isLaunch: false)
        return await drafts.prepareForCombine(draftIDs: draftIDs)
    }

    func finishCombine(ownerDraftID: UUID?, absorbedDraftIDs: [UUID]) async {
        await drafts?.finishCombine(ownerDraftID: ownerDraftID, absorbedDraftIDs: absorbedDraftIDs)
        // Rebinds the owning draft to the combined run.
        await reconcileDrafts(isLaunch: false)
    }

    func handoffSettings(draftID: UUID) -> MeetingHandoffSettings? {
        drafts?.handoffSettings(draftID: draftID)
    }

    func setHandoffSettings(draftID: UUID, _ settings: MeetingHandoffSettings) {
        drafts?.setHandoffSettings(draftID: draftID, settings)
    }

    func participantProfileIDs(draftID: UUID) -> [UUID] {
        drafts?.participantProfileIDs(draftID: draftID) ?? []
    }

    func setParticipantProfileIDs(draftID: UUID, _ profileIDs: [UUID]) {
        drafts?.setParticipantProfileIDs(draftID: draftID, profileIDs)
    }

    func speakerHints(draftID: UUID) -> MeetingSpeakerHints? {
        drafts?.speakerHints(draftID: draftID)
    }

    func setMaximumSpeakers(draftID: UUID, _ maximum: Int?) {
        drafts?.setMaximumSpeakers(draftID: draftID, maximum)
    }
}

extension TranscriptionHostService: MeetingSendControlling {
    func queueSend(draftID: UUID) async -> String? {
        if drafts == nil { await openDrafts() }
        guard let sendRunner else { return "Sending to an agent is not available right now." }
        let failure = await sendRunner.queueSend(draftID: draftID)
        await refreshReview()
        return failure
    }

    func cancelSend(draftID: UUID, operationID: UUID?) async -> String? {
        let failure = await sendRunner?.cancelSend(draftID: draftID, operationID: operationID)
        await refreshReview()
        return failure
    }

    func confirmSend(draftID: UUID, operationID: UUID?, interactive: Bool) async {
        await sendRunner?.confirmSend(draftID: draftID, operationID: operationID, interactive: interactive)
        await refreshReview()
    }

    func retrySend(draftID: UUID) async {
        await sendRunner?.retrySend(draftID: draftID)
        await refreshReview()
    }

    func clearSendOutcome(draftID: UUID) async {
        await sendRunner?.clearSendOutcome(draftID: draftID)
        await refreshReview()
    }
}

/// A weak reference to a main-actor object, held by a `Sendable` value that
/// must not keep it alive. `value` is only ever read on the main actor.
final class WeakMainActorReference<Value: AnyObject>: @unchecked Sendable {
    weak var value: Value?
    init(_ value: Value) { self.value = value }
}

/// The window's side of dropping files: a thin hop onto the main actor, where
/// the host service lives. Held weakly so the view model never keeps the host
/// alive on its own.
private struct DroppedFileImporter: TranscriptFileImporting {
    private let host: WeakMainActorReference<TranscriptionHostService>

    init(host: TranscriptionHostService) {
        self.host = WeakMainActorReference(host)
    }

    func importFiles(at urls: [URL]) async -> TranscriptImportOutcome {
        guard let host = await MainActor.run(body: { host.value }) else {
            return TranscriptImportOutcome(queuedCount: 0, refusals: urls.map {
                .init(url: $0, message: "Transcription is not available right now.")
            })
        }
        return await host.importDroppedFiles(at: urls)
    }
}

private struct TranscriptReprocessor: TranscriptReprocessing {
    private let host: WeakMainActorReference<TranscriptionHostService>

    init(host: TranscriptionHostService) {
        self.host = WeakMainActorReference(host)
    }

    func reprocess(fileID: TranscriptReviewFile.ID, speakerCount: TranscriptionSpeakerCount) async -> TranscriptReprocessingOutcome {
        guard let host = await MainActor.run(body: { host.value }) else {
            return TranscriptReprocessingOutcome(message: "Transcription is not available right now.", isFailure: true)
        }
        return await host.reprocessTranscript(fileID: fileID, speakerCount: speakerCount)
    }
}

private struct TranscriptRetranscriber: TranscriptRetranscribing {
    private let host: WeakMainActorReference<TranscriptionHostService>

    init(host: TranscriptionHostService) {
        self.host = WeakMainActorReference(host)
    }

    func retranscribe(fileID: TranscriptReviewFile.ID) async -> TranscriptReprocessingOutcome {
        guard let host = await MainActor.run(body: { host.value }) else {
            return TranscriptReprocessingOutcome(message: "Transcription is not available right now.", isFailure: true)
        }
        return await host.retranscribeTranscript(fileID: fileID)
    }
}

/// Stands in for the helper when it cannot be found, so the coordinator still
/// exists and a job fails with the locator's reason rather than at launch.
private struct UnavailableWorkerStageRunner: TranscriptionStageRunning {
    let reason: String
    let hostStageRunner: any TranscriptionStageRunning

    func run(stage: TranscriptionJobState, job: TranscriptionJob) async throws -> TranscriptionStageOutput {
        switch stage {
        case .reconcilingTimings, .assembling:
            return try await hostStageRunner.run(stage: stage, job: job)
        default:
            throw TranscriptionHostError.workerUnavailable(reason)
        }
    }
}

/// Enrolling a voice needs an embedding from the pinned model, which the helper
/// only produces as part of a full run today. Naming people still works; this
/// refuses clearly instead of writing a signature from something else.
private struct WorkerSpeakerEmbeddingExtractor: SpeakerEmbeddingExtracting {
    let installation: WorkerInstallation

    func extract(_ request: SpeakerEmbeddingExtractionRequest) async throws -> [ExtractedSpeakerEmbedding] {
        let modelsDirectory = installation.modelsDirectoryURL
        let accessing = modelsDirectory?.startAccessingSecurityScopedResource() == true
        defer { if accessing { modelsDirectory?.stopAccessingSecurityScopedResource() } }
        let client = WorkerClient(configuration: .init(installation: installation))
        do {
            _ = try await client.handshake()
            let result = try await client.extractEmbedding(
                sourceURL: request.audioFileURL,
                ranges: request.ranges.map {
                    WorkerEmbeddingRange(
                        startSeconds: Double($0.startMs) / 1_000,
                        endSeconds: Double($0.endMs) / 1_000
                    )
                },
                clipOutputURL: request.clipOutputURL
            )
            await client.shutdown()
            return [ExtractedSpeakerEmbedding(
                vector: result.vector,
                format: SpeakerPinnedEmbeddingFormat.workerFormat(
                    modelID: result.modelID,
                    modelRevision: result.modelRevision,
                    preprocessingVersion: result.preprocessingVersion,
                    normalizationVersion: result.normalizationVersion
                ),
                usableSpeechDuration: result.usableSpeechDuration,
                clipURL: request.clipOutputURL
            )]
        } catch {
            await client.shutdown()
            throw error
        }
    }
}

private struct UnavailableEmbeddingExtractor: SpeakerEmbeddingExtracting {
    let reason: String

    func extract(_ request: SpeakerEmbeddingExtractionRequest) async throws -> [ExtractedSpeakerEmbedding] {
        throw TranscriptionHostError.embeddingUnavailable(reason)
    }
}

enum TranscriptionHostError: LocalizedError {
    case workerUnavailable(String)
    case embeddingUnavailable(String)

    var errorDescription: String? {
        switch self {
        case let .workerUnavailable(reason):
            "The transcription helper is not available: \(reason)"
        case let .embeddingUnavailable(reason):
            "Remembering a voice needs the transcription helper: \(reason)"
        }
    }
}
