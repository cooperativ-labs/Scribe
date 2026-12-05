import Foundation

/// The trimmed text, or nil when nothing but whitespace is left. The one
/// normalisation every handoff field and draft title shares.
func nonEmpty(_ text: String?) -> String? {
    guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
    return trimmed
}

/// Turning a tray's or draft's handoff settings into a send, against what is
/// installed and connected now. The tray and the queued-send runner both
/// resolve through here; each maps a `Problem` to its own wording.
public extension MeetingHandoffSettings {
    /// What a send goes out with once the settings are resolved: the agent
    /// and folder found, and the text trimmed and defaulted the way
    /// `TranscriptAgentRequest` does.
    struct Resolved: Equatable, Sendable {
        public let agent: TranscriptAgent
        public let folder: TranscriptAgentFolder?
        public let model: String?
        public let effort: TranscriptAgentEffort?
        public let mcpURL: String?
        public let instruction: String
    }

    /// Why the settings cannot be sent, first failure first.
    enum Problem: Error, Equatable, Sendable {
        /// The host's own reason nothing can be sent.
        case unavailable(String)
        case noAgentChosen
        /// The chosen agent is not installed; carries its ID.
        case agentNotInstalled(String)
        /// A folder named explicitly is no longer connected.
        case folderNotConnected
        /// The folder is connected but has moved or been removed.
        case folderUnreachable(TranscriptAgentFolder)
        case invalidMCPURL
    }

    /// The agent named, if it is installed.
    func agent(in environment: TranscriptAgentEnvironment) -> TranscriptAgent? {
        guard let agentID else { return nil }
        return environment.agents.first { $0.id == agentID }
    }

    /// The effort to send, or nil for the agent's own (and always nil for an
    /// agent that takes none).
    func effort(for agent: TranscriptAgent?) -> TranscriptAgentEffort? {
        guard agent?.supportsEffort == true else { return nil }
        return effort.flatMap(TranscriptAgentEffort.init(rawValue:))
    }

    /// Where the agent will work. `unset` means the default: the first
    /// connected folder that is still there, else the first connected one,
    /// else none. A folder named explicitly but no longer connected resolves
    /// to nil and is reported as `folderNotConnected`, never silently replaced.
    func folder(in environment: TranscriptAgentEnvironment) -> TranscriptAgentFolder? {
        switch folder {
        case .unset: environment.folders.first(where: \.isReachable) ?? environment.folders.first
        case .none: nil
        case .folder(let id): environment.folders.first { $0.id == id }
        }
    }

    /// True when the settings name a folder that is no longer connected.
    func folderIsMissing(in environment: TranscriptAgentEnvironment) -> Bool {
        guard case .folder(let id) = folder else { return false }
        return !environment.folders.contains { $0.id == id }
    }

    /// The send these settings describe, or the first reason there is none.
    func resolve(in environment: TranscriptAgentEnvironment) -> Result<Resolved, Problem> {
        if let reason = environment.unavailableReason { return .failure(.unavailable(reason)) }
        guard let agentID else { return .failure(.noAgentChosen) }
        guard let agent = agent(in: environment) else { return .failure(.agentNotInstalled(agentID)) }
        if folderIsMissing(in: environment) { return .failure(.folderNotConnected) }
        let folder = folder(in: environment)
        if let folder, !folder.isReachable { return .failure(.folderUnreachable(folder)) }
        guard Self.isAcceptableMCPURL(mcpURL) else { return .failure(.invalidMCPURL) }
        return .success(Resolved(
            agent: agent,
            folder: folder,
            model: nonEmpty(model),
            effort: effort(for: agent),
            mcpURL: nonEmpty(mcpURL),
            instruction: nonEmpty(prompt) ?? TranscriptAgentRequest.defaultInstruction
        ))
    }

    /// Empty is fine — the URL is optional — but what is there has to be one.
    static func isAcceptableMCPURL(_ text: String) -> Bool {
        guard let trimmed = nonEmpty(text) else { return true }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "http" || scheme == "https") && url.host?.isEmpty == false
    }
}
