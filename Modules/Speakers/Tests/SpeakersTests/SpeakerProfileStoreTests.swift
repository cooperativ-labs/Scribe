import Foundation
import Testing

@testable import Speakers

private struct Workspace: ~Copyable {
    let url: URL

    init(_ name: String) throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SpeakersTests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

private let wespeakerV1 = SpeakerEmbeddingModelIdentity(modelID: "wespeaker", revision: "1")
private let wespeakerV2 = SpeakerEmbeddingModelIdentity(modelID: "wespeaker", revision: "2")

private func signatureDraft(
    vector: [Float] = [0.1, 0.2, 0.3, 0.4],
    model: SpeakerEmbeddingModelIdentity = wespeakerV1,
    clipURL: URL? = nil,
    sourceID: String = "transcript-1",
    ranges: [SpeakerTimeRange] = [SpeakerTimeRange(startMs: 1_000, endMs: 4_000)]
) -> SpeakerSignatureDraft {
    SpeakerSignatureDraft(
        embeddingVector: vector,
        embeddingModel: model,
        preprocessingVersion: "prep-1",
        normalizationVersion: "norm-1",
        transformVersion: "transform-1",
        usableSpeechDuration: 24,
        enrollmentSourceID: sourceID,
        selectedTimeRanges: ranges,
        retainedClipURL: clipURL
    )
}

@Test
func emptyStoreHasZeroRevisionAndNoProfiles() async throws {
    let workspace = try Workspace("empty")
    let store = try SpeakerProfileStore(directoryURL: workspace.url)

    #expect(try await store.revision() == SpeakerLibraryRevision(sequence: 0))
    #expect(try await store.profiles().isEmpty)
    #expect(try await store.people().isEmpty)
    #expect(try await store.snapshot().matchingEligibleProfiles.isEmpty)
    #expect(try await store.currentEmbeddingModel() == nil)
}

@Test
func createProfileFromEmptyStorePersistsStableIdentity() async throws {
    let workspace = try Workspace("create")
    let store = try SpeakerProfileStore(directoryURL: workspace.url)
    let profileID = UUID()

    let created = try await store.createProfile(
        SpeakerProfileDraft(displayName: " Jake ", profileID: profileID)
    )

    #expect(created.profileID == profileID)
    #expect(created.displayName == "Jake")
    #expect(created.automaticMatchingEnabled)
    #expect(created.signatures.isEmpty)
    #expect(!created.isMatchingEligible)
    #expect(created.personRef == SpeakerPersonRef(profileID: profileID, displayName: "Jake"))
    #expect(try await store.revision() == SpeakerLibraryRevision(sequence: 1))

    let reopened = try SpeakerProfileStore(directoryURL: workspace.url)
    let loaded = try #require(await reopened.profile(id: profileID))
    #expect(loaded.displayName == "Jake")
    #expect(loaded.profileID == profileID)
    #expect(try await reopened.person(id: profileID)?.displayName == "Jake")
}

@Test
func writesToMatchingDataBumpLibraryRevision() async throws {
    let workspace = try Workspace("revision")
    let store = try SpeakerProfileStore(directoryURL: workspace.url)
    #expect(try await store.revision().sequence == 0)

    let profile = try await store.createProfile(SpeakerProfileDraft(displayName: "Sarah"))
    #expect(try await store.revision().sequence == 1)

    try await store.renameProfile(profileID: profile.profileID, displayName: "Sarah K")
    #expect(try await store.revision().sequence == 2)

    try await store.addSignature(profileID: profile.profileID, draft: signatureDraft())
    #expect(try await store.revision().sequence == 3)

    try await store.setAutomaticMatchingEnabled(profileID: profile.profileID, enabled: false)
    #expect(try await store.revision().sequence == 4)

    let signatureID = try #require(await store.profile(id: profile.profileID)?.signatures.first?.signatureID)
    try await store.removeSignature(profileID: profile.profileID, signatureID: signatureID)
    #expect(try await store.revision().sequence == 5)

    try await store.setCurrentEmbeddingModel(wespeakerV1)
    #expect(try await store.revision().sequence == 6)

    try await store.deleteProfile(profileID: profile.profileID)
    #expect(try await store.revision().sequence == 7)
}

@Test
func deletionRemovesProfileSignaturesAndClipsAndPreventsFutureMatching() async throws {
    let workspace = try Workspace("delete")
    let store = try SpeakerProfileStore(directoryURL: workspace.url)
    let clipSource = workspace.url.appendingPathComponent("source.wav")
    try Data("clip".utf8).write(to: clipSource)

    let profile = try await store.createProfile(SpeakerProfileDraft(displayName: "Alex"))
    let enrolled = try await store.addSignature(
        profileID: profile.profileID,
        draft: signatureDraft(clipURL: clipSource)
    )
    let clipURL = try #require(enrolled.signatures.first?.retainedClipURL)
    #expect(FileManager.default.fileExists(atPath: clipURL.path))
    #expect(clipURL.path.contains("/clips/"))
    #expect(clipURL.path.hasPrefix(workspace.url.path))
    #expect(try await store.snapshot().matchingEligibleProfiles.map(\.profileID) == [profile.profileID])

    try await store.deleteProfile(profileID: profile.profileID)

    #expect(try await store.profile(id: profile.profileID) == nil)
    #expect(try await store.person(id: profile.profileID) == nil)
    #expect(try await store.snapshot().matchingEligibleProfiles.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: clipURL.path))
    #expect(try await store.revision().sequence == 3)
}

@Test
func disableMatchingLeavesProfileButExcludesItFromAutomaticMatching() async throws {
    let workspace = try Workspace("disable")
    let store = try SpeakerProfileStore(directoryURL: workspace.url)
    let profile = try await store.createProfile(SpeakerProfileDraft(displayName: "Riley"))
    try await store.addSignature(profileID: profile.profileID, draft: signatureDraft())
    #expect(try await store.profile(id: profile.profileID)?.isMatchingEligible == true)

    let disabled = try await store.setAutomaticMatchingEnabled(profileID: profile.profileID, enabled: false)
    #expect(!disabled.automaticMatchingEnabled)
    #expect(!disabled.isMatchingEligible)
    #expect(disabled.signatures.count == 1)
    #expect(try await store.person(id: profile.profileID)?.displayName == "Riley")
    #expect(try await store.snapshot().matchingEligibleProfiles.isEmpty)
}

@Test
func embeddingModelVersionChangeMarksSignaturesIncompatible() async throws {
    let workspace = try Workspace("incompatible")
    let store = try SpeakerProfileStore(directoryURL: workspace.url)
    let profile = try await store.createProfile(SpeakerProfileDraft(displayName: "Morgan"))
    try await store.addSignature(profileID: profile.profileID, draft: signatureDraft(model: wespeakerV1))
    try await store.setCurrentEmbeddingModel(wespeakerV1)

    var loaded = try #require(await store.profile(id: profile.profileID))
    #expect(loaded.signatures.first?.compatibility == .compatible)
    #expect(loaded.isMatchingEligible)

    try await store.setCurrentEmbeddingModel(wespeakerV2)
    loaded = try #require(await store.profile(id: profile.profileID))
    #expect(loaded.signatures.first?.compatibility == .needsReenrollment)
    #expect(!loaded.isMatchingEligible)
    #expect(loaded.signatures.first?.embeddingVector == [0.1, 0.2, 0.3, 0.4])

    try await store.setCurrentEmbeddingModel(wespeakerV1)
    loaded = try #require(await store.profile(id: profile.profileID))
    #expect(loaded.signatures.first?.compatibility == .compatible)
    #expect(loaded.isMatchingEligible)
}

@Test
func newSignatureFromOldModelIsMarkedIncompatibleWhenCurrentModelChanged() async throws {
    let workspace = try Workspace("stale-enroll")
    let store = try SpeakerProfileStore(directoryURL: workspace.url)
    try await store.setCurrentEmbeddingModel(wespeakerV2)
    let profile = try await store.createProfile(SpeakerProfileDraft(displayName: "Casey"))
    let enrolled = try await store.addSignature(
        profileID: profile.profileID,
        draft: signatureDraft(model: wespeakerV1)
    )
    #expect(enrolled.signatures.first?.compatibility == .needsReenrollment)
    #expect(!enrolled.isMatchingEligible)
}

@Test
func exportIdentityOmitsVectorsAndClips() async throws {
    let workspace = try Workspace("export")
    let store = try SpeakerProfileStore(directoryURL: workspace.url)
    let clipSource = workspace.url.appendingPathComponent("source.wav")
    try Data("clip".utf8).write(to: clipSource)
    let profile = try await store.createProfile(SpeakerProfileDraft(displayName: "Jordan"))
    try await store.addSignature(profileID: profile.profileID, draft: signatureDraft(clipURL: clipSource))
    let matchingInput = try await store.snapshot()
    let markerAddress = "export-privacy-marker@example.com"
    try await store.addEmailAddress(profileID: profile.id, address: markerAddress)
    let loaded = try #require(await store.profile(id: profile.profileID))

    #expect(try await store.snapshot() == matchingInput)
    let data = try JSONEncoder().encode(loaded.personRef)
    #expect(!String(decoding: data, as: UTF8.self).contains(markerAddress))
    let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(object.keys) == ["profileID", "displayName"])
    #expect(object["displayName"] as? String == "Jordan")
    #expect(object["embeddingVector"] == nil)
    #expect(object["signatures"] == nil)
    #expect(object["retainedClipURL"] == nil)

    let support = try SpeakersModule.applicationSupportDirectory()
    #expect(support.path.contains("Application Support"))
    #expect(support.lastPathComponent == "Speakers")
    #expect(!support.path.contains("Meeting Transcripts"))
}

@Test
func emailMigrationPreservesExistingVoiceDataAndOwner() async throws {
    let workspace = try Workspace("email-migration")
    let store = try SpeakerProfileStore(directoryURL: workspace.url)
    let clipSource = workspace.url.appendingPathComponent("source.wav")
    let clipData = Data("saved clip".utf8)
    try clipData.write(to: clipSource)
    let profile = try await store.createProfile(.init(displayName: "Ana"))
    let enrolled = try await store.addSignature(profileID: profile.id, draft: signatureDraft(clipURL: clipSource))
    try await store.setOwner(profileID: profile.id)
    try await store.setCurrentEmbeddingModel(wespeakerV1)
    let previousSnapshot = try await store.snapshot()

    // Recreate the prior schema while retaining the real profile, model, and voice data.
    let legacyDatabase = try SQLiteDatabase(fileURL: store.databaseURL)
    try legacyDatabase.execute("DROP TABLE profile_emails;")

    let migrated = try SpeakerProfileStore(directoryURL: workspace.url)
    #expect(try await migrated.emailAddressesByProfile()[profile.id, default: []].isEmpty)
    try await migrated.addEmailAddress(profileID: profile.id, address: "ana@example.com")
    #expect(try await migrated.snapshot() == previousSnapshot)
    #expect(try await migrated.currentEmbeddingModel() == wespeakerV1)
    #expect(try await migrated.owner() == enrolled.personRef)
    let clipURL = try #require(enrolled.signatures.first?.retainedClipURL)
    #expect(try Data(contentsOf: clipURL) == clipData)
}

@Test
func emailAddressesPersistAndEditsAndDeletesAreScopedToOneProfile() async throws {
    let workspace = try Workspace("email-crud")
    let store = try SpeakerProfileStore(directoryURL: workspace.url)
    let ana = try await store.createProfile(.init(displayName: "Ana"))
    let ben = try await store.createProfile(.init(displayName: "Ben"))
    let revision = try await store.revision()
    let workAddress = "Ana.W+Work@Example.com"
    let workKey = "ana.w+work@example.com"
    let sharedAddress = "shared@example.com"

    try await store.addEmailAddress(profileID: ana.id, address: " \(workAddress)\n")
    try await store.addEmailAddress(profileID: ana.id, address: sharedAddress)
    try await store.addEmailAddress(profileID: ben.id, address: sharedAddress)
    await #expect(throws: SpeakerProfileEmailError.duplicateAddress) {
        try await store.addEmailAddress(profileID: ana.id, address: workKey)
    }

    let reopened = try SpeakerProfileStore(directoryURL: workspace.url)
    #expect(try await reopened.emailAddressesByProfile()[ana.id, default: []] == [workAddress, sharedAddress])
    let matches = try await reopened.profileIDs(
        forAddressKeys: [workAddress, workKey, " SHARED@example.com ", "anaw@example.com"]
    )
    #expect(matches == [workKey: [ana.id], sharedAddress: [ana.id, ben.id]])

    await #expect(throws: SpeakerProfileEmailError.duplicateAddress) {
        try await reopened.updateEmailAddress(profileID: ana.id, oldAddress: workAddress, newAddress: sharedAddress)
    }
    #expect(try await reopened.emailAddressesByProfile()[ana.id, default: []] == [workAddress, sharedAddress])
    try await reopened.updateEmailAddress(profileID: ana.id, oldAddress: workKey, newAddress: workKey)
    #expect(try await reopened.emailAddressesByProfile()[ana.id, default: []] == [workKey, sharedAddress])
    let updatedKey = "consulting@example.com"
    try await reopened.updateEmailAddress(profileID: ana.id, oldAddress: workAddress, newAddress: updatedKey)
    #expect(try await store.profileIDs(forAddressKeys: [workKey, updatedKey]) == [updatedKey: [ana.id]])

    try await reopened.removeEmailAddress(profileID: ana.id, address: updatedKey.uppercased())
    await #expect(throws: SpeakerProfileEmailError.addressNotFound) {
        try await reopened.removeEmailAddress(profileID: ana.id, address: updatedKey)
    }
    await #expect(throws: SpeakerProfileEmailError.addressNotFound) {
        try await reopened.updateEmailAddress(profileID: ana.id, oldAddress: updatedKey, newAddress: workKey)
    }
    #expect(try await store.emailAddressesByProfile()[ana.id, default: []] == [sharedAddress])
    #expect(try await store.revision() == revision)
    #expect(try await store.snapshot().matchingEligibleProfiles.isEmpty)

    try await reopened.deleteProfile(profileID: ana.id)
    #expect(try await store.profileIDs(forAddressKeys: [sharedAddress]) == [sharedAddress: [ben.id]])
    await #expect(throws: SpeakerProfileStoreError.profileNotFound(ana.id)) {
        try await store.addEmailAddress(profileID: ana.id, address: updatedKey)
    }
    _ = try await store.createProfile(.init(displayName: "Ana", profileID: ana.id))
    #expect(try await store.emailAddressesByProfile()[ana.id, default: []].isEmpty)
}

@Test(arguments: [
    "", "example.com", "@example.com", "ana@", "ana@@example.com",
    "ana @example.com", "ana@exam\nple.com", "ana@example.com\u{0}",
    String(repeating: "a", count: 243) + "@example.com",
])
func invalidEmailAddressDoesNotChangeStoredAliases(address: String) async throws {
    let workspace = try Workspace("email-validation")
    let store = try SpeakerProfileStore(directoryURL: workspace.url)
    let profile = try await store.createProfile(.init(displayName: "Ana"))
    let savedAddress = "ana@example.com"
    try await store.addEmailAddress(profileID: profile.id, address: savedAddress)

    await #expect(throws: SpeakerProfileEmailError.invalidAddress) {
        try await store.addEmailAddress(profileID: profile.id, address: address)
    }
    await #expect(throws: SpeakerProfileEmailError.invalidAddress) {
        try await store.updateEmailAddress(profileID: profile.id, oldAddress: savedAddress, newAddress: address)
    }
    #expect(try await store.emailAddressesByProfile()[profile.id, default: []] == [savedAddress])
}

@Test func ownerIsExplicitUniquePersistentAndClearedOnDeletion() async throws {
    let workspace = try Workspace("owner")
    let store = try SpeakerProfileStore(directoryURL: workspace.url)
    #expect(try await store.owner() == nil)
    let first = try await store.createProfile(.init(displayName: "First"))
    let second = try await store.createProfile(.init(displayName: "Second"))
    try await store.setOwner(profileID: first.id)
    try await store.setOwner(profileID: second.id)
    let reopened = try SpeakerProfileStore(directoryURL: workspace.url)
    #expect(try await reopened.owner()?.profileID == second.id)
    try await store.setOwner(profileID: nil)
    #expect(try await reopened.owner() == nil)
    try await store.setOwner(profileID: second.id)
    try await store.deleteProfile(profileID: second.id)
    #expect(try await reopened.owner() == nil)
}

@Test
func speakerArchiveRestoresProfilesAndSkipsExistingIdentities() async throws {
    let workspace = try Workspace("archive")
    let source = try SpeakerProfileStore(directoryURL: workspace.url.appendingPathComponent("source"))
    let destination = try SpeakerProfileStore(directoryURL: workspace.url.appendingPathComponent("destination"))
    let clip = workspace.url.appendingPathComponent("private-clip.wav")
    try Data("retained audio".utf8).write(to: clip)
    let original = try await source.createProfile(SpeakerProfileDraft(displayName: "Jordan"))
    let nameOnly = try await source.createProfile(
        SpeakerProfileDraft(displayName: "Jordan", automaticMatchingEnabled: false)
    )
    try await source.setOwner(profileID: original.id)
    try await source.addEmailAddress(profileID: original.id, address: "Jordan@work.example")
    try await source.addEmailAddress(profileID: original.id, address: "jordan@home.example")
    try await source.addEmailAddress(profileID: nameOnly.id, address: "jordan@work.example")
    let enrolled = try await source.addSignature(
        profileID: original.id, draft: signatureDraft(model: SpeakerPinnedEmbeddingFormat.model, clipURL: clip)
    )
    try await source.setCurrentEmbeddingModel(wespeakerV2)

    let file = workspace.url.appendingPathComponent("profiles.json")
    try await source.exportProfiles(to: file)
    let json = try String(contentsOf: file, encoding: .utf8)
    #expect(!json.contains("retainedClip"))
    #expect(!json.contains("private-clip"))
    #expect(!json.contains("compatibility"))
    #expect(try await destination.importProfiles(from: file) == .init(importedCount: 2, skippedCount: 0))

    let restored = try #require(await destination.profile(id: original.id))
    let signature = try #require(restored.signatures.first)
    let originalSignature = try #require(enrolled.signatures.first)
    #expect(restored.personRef == original.personRef)
    #expect(restored.createdAt == original.createdAt)
    #expect(restored.isMatchingEligible)
    #expect(signature.id == originalSignature.id)
    #expect(signature.embeddingVector == originalSignature.embeddingVector)
    #expect(signature.embeddingModel == SpeakerPinnedEmbeddingFormat.model)
    #expect(signature.selectedTimeRanges == originalSignature.selectedTimeRanges)
    #expect(signature.retainedClipURL == nil)
    #expect(try await destination.profile(id: nameOnly.id) == nameOnly)
    #expect(try await destination.owner() == nil)
    #expect(try await destination.emailAddressesByProfile()[original.id, default: []] == ["Jordan@work.example", "jordan@home.example"])
    #expect(try await destination.profileIDs(forAddressKeys: ["jordan@work.example"]) == [
        "jordan@work.example": [original.id, nameOnly.id]
    ])

    try await destination.renameProfile(profileID: original.id, displayName: "Jordan locally edited")
    let beforeRetry = try await destination.snapshot()
    #expect(try await destination.importProfiles(from: file) == .init(importedCount: 0, skippedCount: 2))
    #expect(try await destination.snapshot() == beforeRetry)

    let newerModelLibrary = try SpeakerProfileStore(directoryURL: workspace.url.appendingPathComponent("newer"))
    try await newerModelLibrary.setCurrentEmbeddingModel(wespeakerV2)
    _ = try await newerModelLibrary.importProfiles(from: file)
    #expect(try await newerModelLibrary.profile(id: original.id)?.signatures.first?.compatibility == .needsReenrollment)
}

@Test
func speakerArchiveRejectsUnsupportedVersionAndRollsBackConflicts() async throws {
    let workspace = try Workspace("archive-rollback")
    let source = try SpeakerProfileStore(directoryURL: workspace.url.appendingPathComponent("source"))
    let destination = try SpeakerProfileStore(directoryURL: workspace.url.appendingPathComponent("destination"))
    let first = try await source.createProfile(SpeakerProfileDraft(displayName: "First"))
    try await source.addEmailAddress(profileID: first.id, address: "first@example.org")
    let second = try await source.createProfile(SpeakerProfileDraft(displayName: "Second"))
    let local = try await destination.createProfile(SpeakerProfileDraft(displayName: "Local"))
    let signature = signatureDraft()
    try await source.addSignature(profileID: second.id, draft: signature)
    try await destination.addSignature(profileID: local.id, draft: signature)
    let before = try await destination.snapshot()

    let file = workspace.url.appendingPathComponent("profiles.json")
    try await source.exportProfiles(to: file)
    await #expect(throws: SpeakerProfileStoreError.self) {
        try await destination.importProfiles(from: file)
    }
    #expect(try await destination.snapshot() == before)
    #expect(try await destination.emailAddressesByProfile().isEmpty)

    try Data(#"{"format":"com.scribe.speaker-profiles","version":2}"#.utf8).write(to: file)
    await #expect(throws: SpeakerProfileArchiveError.self) {
        try await destination.importProfiles(from: file)
    }
    #expect(try await destination.snapshot() == before)
}

@Test func storeErrorsDescribeThemselves() {
    let error: any Error = SpeakerProfileStoreError.invalidDisplayName
    #expect(error.localizedDescription == "Enter a name for this person.")
    #expect((SpeakerProfileStoreError.sqlite("disk full") as any Error).localizedDescription
        == "The speaker library could not be updated: disk full")
}

@Test func workerFormatMatchesThePinnedFormatForThePinnedModel() {
    let format = SpeakerPinnedEmbeddingFormat.workerFormat(
        modelID: SpeakerPinnedEmbeddingFormat.modelID,
        modelRevision: "other",
        preprocessingVersion: SpeakerPinnedEmbeddingFormat.preprocessingVersion,
        normalizationVersion: SpeakerPinnedEmbeddingFormat.normalizationVersion
    )
    #expect(format.model.revision == "other")
    #expect(format.transformVersion == SpeakerPinnedEmbeddingFormat.transformVersion)
    #expect(format != SpeakerPinnedEmbeddingFormat.current)
}
