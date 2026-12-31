import Foundation

/// Independent service contract for the speaker library.
///
/// Transcription and other modules depend on this protocol so they share the
/// same person IDs (`SpeakerPersonRef.profileID`) without importing SQLite
/// details or voice embeddings.
public protocol SpeakerLibrary: Sendable {
    /// The person marked as this library's owner, or nil when nobody is.
    func owner() async throws -> SpeakerPersonRef?
    func snapshot() async throws -> SpeakerLibrarySnapshot
}
