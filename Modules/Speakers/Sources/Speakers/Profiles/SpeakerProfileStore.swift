import Foundation

public enum SpeakerProfileEmailError: LocalizedError, Sendable, Equatable {
    case invalidAddress
    case duplicateAddress
    case addressNotFound

    public var errorDescription: String? {
        switch self {
        case .invalidAddress: "Enter a valid email address."
        case .duplicateAddress: "Already on this profile."
        case .addressNotFound: "That email address is no longer on this profile."
        }
    }
}

/// SQLite speaker library stored under a local directory.
///
/// The production directory is Application Support; tests pass a temporary
/// folder. Signature vectors and enrollment clips are files in that directory
/// and are never part of `SpeakerPersonRef`.
public actor SpeakerProfileStore: SpeakerLibrary {
    public nonisolated static let databaseFileName = "library.sqlite"
    public nonisolated static let clipsDirectoryName = "clips"

    public nonisolated let directoryURL: URL
    public nonisolated let databaseURL: URL

    private let database: SQLiteDatabase
    private let jsonEncoder: JSONEncoder
    private let jsonDecoder: JSONDecoder

    public init(directoryURL: URL) throws {
        self.directoryURL = directoryURL
        self.databaseURL = directoryURL.appendingPathComponent(Self.databaseFileName)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        self.database = try SQLiteDatabase(fileURL: databaseURL)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.jsonEncoder = encoder
        self.jsonDecoder = JSONDecoder()
        try database.execute(Self.schemaSQL)
    }

    nonisolated public static func openApplicationSupportLibrary() throws -> SpeakerProfileStore {
        try SpeakerProfileStore(directoryURL: SpeakersModule.applicationSupportDirectory())
    }

    public func owner() async throws -> SpeakerPersonRef? {
        let statement = try database.prepare("SELECT profile_id FROM library_owner WHERE id = 1;")
        guard try statement.step(), let id = UUID(uuidString: statement.string(at: 0)) else { return nil }
        return try person(id: id)
    }

    public func setOwner(profileID: UUID?) throws {
        if let profileID { _ = try requiredProfile(profileID) }
        try database.transaction {
            try database.execute("DELETE FROM library_owner;")
            if let profileID {
                let statement = try database.prepare("INSERT INTO library_owner (id, profile_id) VALUES (1, ?);")
                try statement.bind(index: 1, text: profileID.uuidString)
                try statement.step()
            }
            try bumpRevision()
        }
    }

    public func revision() throws -> SpeakerLibraryRevision {
        try loadRevision()
    }

    public func snapshot() throws -> SpeakerLibrarySnapshot {
        SpeakerLibrarySnapshot(revision: try loadRevision(), profiles: try loadProfiles(profileID: nil))
    }

    public func people() throws -> [SpeakerPersonRef] {
        try loadProfiles(profileID: nil).map(\.personRef)
    }

    public func person(id: UUID) throws -> SpeakerPersonRef? {
        try loadProfiles(profileID: id).first?.personRef
    }

    public func profile(id: UUID) throws -> SpeakerProfile? {
        try loadProfiles(profileID: id).first
    }

    public func profiles() throws -> [SpeakerProfile] {
        try loadProfiles(profileID: nil)
    }

    public func matchingEligibleProfiles() throws -> [SpeakerProfile] {
        try loadProfiles(profileID: nil).filter(\.isMatchingEligible)
    }

    public func currentEmbeddingModel() throws -> SpeakerEmbeddingModelIdentity? {
        try loadCurrentEmbeddingModel()
    }

    // Email aliases are local calendar lookup data, separate from SpeakerLibrary's matching inputs.
    public func emailAddresses(profileID: UUID) throws -> [String] {
        let statement = try database.prepare(
            """
            SELECT profile_emails.address FROM profiles
            LEFT JOIN profile_emails ON profile_emails.profile_id = profiles.profile_id
            WHERE profiles.profile_id = ?
            ORDER BY profile_emails.created_at, profile_emails.address_key;
            """
        )
        try statement.bind(index: 1, text: profileID.uuidString)
        guard try statement.step() else {
            throw SpeakerProfileStoreError.profileNotFound(profileID)
        }
        var addresses: [String] = []
        repeat {
            if let address = statement.optionalString(at: 0) { addresses.append(address) }
        } while try statement.step()
        return addresses
    }

    /// Every stored address, grouped by profile in the order it was added.
    public func emailAddressesByProfile() throws -> [UUID: [String]] {
        let statement = try database.prepare(
            "SELECT profile_id, address FROM profile_emails ORDER BY created_at, address_key;"
        )
        var addresses: [UUID: [String]] = [:]
        while try statement.step() {
            let profileID = try uuid(statement.string(at: 0), field: "profile_id")
            addresses[profileID, default: []].append(statement.string(at: 1))
        }
        return addresses
    }

    public func addEmailAddress(profileID: UUID, address: String) throws {
        let address = try Self.validatedEmailAddress(address)
        let key = Self.emailAddressKey(address)
        try database.transaction {
            try requireEmailProfile(profileID)
            try insertEmailAddress(profileID: profileID, address: address, key: key, createdAt: Date())
        }
    }

    public func updateEmailAddress(profileID: UUID, oldAddress: String, newAddress: String) throws {
        let oldKey = Self.emailAddressKey(try Self.validatedEmailAddress(oldAddress))
        let address = try Self.validatedEmailAddress(newAddress)
        let key = Self.emailAddressKey(address)
        try database.transaction {
            try requireEmailProfile(profileID)
            let statement = try database.prepare(
                """
                UPDATE OR IGNORE profile_emails SET address_key = ?, address = ?
                WHERE profile_id = ? AND address_key = ? RETURNING 1;
                """
            )
            try statement.bind(index: 1, text: key)
            try statement.bind(index: 2, text: address)
            try statement.bind(index: 3, text: profileID.uuidString)
            try statement.bind(index: 4, text: oldKey)
            if try statement.step() {
                try statement.step()
                return
            }

            let existing = try database.prepare(
                "SELECT 1 FROM profile_emails WHERE profile_id = ? AND address_key = ?;"
            )
            try existing.bind(index: 1, text: profileID.uuidString)
            try existing.bind(index: 2, text: oldKey)
            guard try existing.step() else { throw SpeakerProfileEmailError.addressNotFound }
            throw SpeakerProfileEmailError.duplicateAddress
        }
    }

    public func removeEmailAddress(profileID: UUID, address: String) throws {
        let key = Self.emailAddressKey(try Self.validatedEmailAddress(address))
        try database.transaction {
            try requireEmailProfile(profileID)
            let statement = try database.prepare(
                "DELETE FROM profile_emails WHERE profile_id = ? AND address_key = ? RETURNING 1;"
            )
            try statement.bind(index: 1, text: profileID.uuidString)
            try statement.bind(index: 2, text: key)
            guard try statement.step() else { throw SpeakerProfileEmailError.addressNotFound }
            try statement.step()
        }
    }

    /// Returns every profile for each matched, normalized key, including ambiguous matches.
    public func profileIDs(forAddressKeys addresses: Set<String>) throws -> [String: Set<UUID>] {
        let keys = Set(addresses.map(Self.emailAddressKey))
        guard !keys.isEmpty else { return [:] }
        let statement = try database.prepare(
            """
            SELECT address_key, profile_id FROM profile_emails
            WHERE address_key IN (SELECT value FROM json_each(?));
            """
        )
        try statement.bind(index: 1, text: encodeJSON(Array(keys)))
        var matches: [String: Set<UUID>] = [:]
        while try statement.step() {
            let profileID = try uuid(statement.string(at: 1), field: "profile_id")
            matches[statement.string(at: 0), default: []].insert(profileID)
        }
        return matches
    }

    public nonisolated static func emailAddressKey(_ address: String) -> String {
        address.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .precomposedStringWithCanonicalMapping
    }

    @discardableResult
    public func createProfile(_ draft: SpeakerProfileDraft) throws -> SpeakerProfile {
        let displayName = try Self.normalizedDisplayName(draft.displayName)
        let now = Date()
        try database.transaction {
            if try loadProfiles(profileID: draft.profileID).first != nil {
                throw SpeakerProfileStoreError.profileAlreadyExists(draft.profileID)
            }
            try insertProfile(
                id: draft.profileID, name: displayName, automaticMatchingEnabled: draft.automaticMatchingEnabled,
                createdAt: now, updatedAt: now
            )
            try bumpRevision()
        }
        return try requiredProfile(draft.profileID)
    }

    @discardableResult
    public func renameProfile(profileID: UUID, displayName: String) throws -> SpeakerProfile {
        let displayName = try Self.normalizedDisplayName(displayName)
        try mutateProfile(
            profileID: profileID,
            sql: "UPDATE profiles SET display_name = ?, updated_at = ? WHERE profile_id = ?;"
        ) { statement in
            try statement.bind(index: 1, text: displayName)
            try statement.bind(index: 2, double: Date().timeIntervalSince1970)
            try statement.bind(index: 3, text: profileID.uuidString)
        }
        return try requiredProfile(profileID)
    }

    @discardableResult
    public func setAutomaticMatchingEnabled(profileID: UUID, enabled: Bool) throws -> SpeakerProfile {
        try mutateProfile(
            profileID: profileID,
            sql: "UPDATE profiles SET automatic_matching_enabled = ?, updated_at = ? WHERE profile_id = ?;"
        ) { statement in
            try statement.bind(index: 1, bool: enabled)
            try statement.bind(index: 2, double: Date().timeIntervalSince1970)
            try statement.bind(index: 3, text: profileID.uuidString)
        }
        return try requiredProfile(profileID)
    }

    @discardableResult
    public func addSignature(profileID: UUID, draft: SpeakerSignatureDraft) throws -> SpeakerProfile {
        guard !draft.embeddingVector.isEmpty else {
            throw SpeakerProfileStoreError.emptyEmbeddingVector
        }
        _ = try requiredProfile(profileID)

        var copiedClipPath: String?
        do {
            if let sourceURL = draft.retainedClipURL {
                copiedClipPath = try copyClip(from: sourceURL, signatureID: draft.signatureID)
            }
            try database.transaction {
                try insertSignature(
                    profileID: profileID, draft: draft, copiedClipPath: copiedClipPath,
                    compatibility: compatibility(for: draft.embeddingModel)
                )
                try touchProfile(profileID: profileID)
                try bumpRevision()
            }
        } catch {
            if let copiedClipPath {
                removeClip(relativePath: copiedClipPath)
            }
            throw error
        }
        return try requiredProfile(profileID)
    }

    public func removeSignature(profileID: UUID, signatureID: UUID) throws {
        let existing = try requiredProfile(profileID)
        guard let signature = existing.signatures.first(where: { $0.signatureID == signatureID }) else {
            throw SpeakerProfileStoreError.signatureNotFound(signatureID)
        }
        try database.transaction {
            let statement = try database.prepare(
                "DELETE FROM signatures WHERE signature_id = ? AND profile_id = ?;"
            )
            try statement.bind(index: 1, text: signatureID.uuidString)
            try statement.bind(index: 2, text: profileID.uuidString)
            try statement.step()
            try touchProfile(profileID: profileID)
            try bumpRevision()
        }
        if let clipURL = signature.retainedClipURL {
            try? FileManager.default.removeItem(at: clipURL)
        }
    }

    public func deleteProfile(profileID: UUID) throws {
        let existing = try requiredProfile(profileID)
        try database.transaction {
            let statement = try database.prepare("DELETE FROM profiles WHERE profile_id = ?;")
            try statement.bind(index: 1, text: profileID.uuidString)
            try statement.step()
            try bumpRevision()
        }
        for signature in existing.signatures {
            if let clipURL = signature.retainedClipURL {
                try? FileManager.default.removeItem(at: clipURL)
            }
        }
    }

    /// Records the embedding model currently in use and marks signatures from
    /// any other model ID or revision as needing reenrollment.
    @discardableResult
    public func setCurrentEmbeddingModel(
        _ model: SpeakerEmbeddingModelIdentity
    ) throws -> SpeakerLibraryRevision {
        try database.transaction {
            let statement = try database.prepare(
                """
                UPDATE library_meta
                SET current_embedding_model_id = ?, current_embedding_model_revision = ?
                WHERE id = 1;
                """
            )
            try statement.bind(index: 1, text: model.modelID)
            try statement.bind(index: 2, text: model.revision)
            try statement.step()

            let mark = try database.prepare(
                """
                UPDATE signatures
                SET compatibility = CASE
                    WHEN embedding_model_id = ? AND embedding_model_revision = ?
                    THEN 'compatible'
                    ELSE 'needsReenrollment'
                END;
                """
            )
            try mark.bind(index: 1, text: model.modelID)
            try mark.bind(index: 2, text: model.revision)
            try mark.step()
            try bumpRevision()
        }
        return try loadRevision()
    }

    /// Saves a portable copy of all profiles, including name-only profiles.
    public func exportProfiles(to url: URL) throws {
        let archive = try database.transaction {
            let addresses = try emailAddressesByProfile()
            return SpeakerProfileArchive(profiles: try profiles().map {
                .init(profile: $0, emailAddresses: addresses[$0.id, default: []])
            })
        }
        let data = try jsonEncoder.encode(archive)
        guard data.count <= SpeakerProfileArchive.maximumFileSize else {
            throw SpeakerProfileArchiveError.fileTooLarge
        }
        try data.write(to: url, options: .atomic)
    }

    /// Restores missing profiles by UUID in a single transaction. Local edits win
    /// on reimport, and names and email addresses are never used as identity keys.
    public func importProfiles(from url: URL) throws -> SpeakerProfileImportResult {
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw SpeakerProfileArchiveError.invalidFile
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = SpeakerProfileArchive.maximumFileSize
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw SpeakerProfileArchiveError.fileTooLarge }
        let archive = try SpeakerProfileArchive.decode(data)

        return try database.transaction {
            var profileIDs: Set<UUID> = []
            var signatureIDs: Set<UUID> = []
            var imported = 0
            let now = Date()
            let localModel = try loadCurrentEmbeddingModel() ?? SpeakerPinnedEmbeddingFormat.model
            for profile in archive.profiles {
                guard profileIDs.insert(profile.profileID).inserted else {
                    throw SpeakerProfileArchiveError.duplicateIdentifier
                }
                let name = try Self.normalizedDisplayName(profile.displayName)
                let addresses = try profile.emailAddresses.map(Self.validatedEmailAddress)
                let keys = addresses.map(Self.emailAddressKey)
                guard !name.utf8.contains(0), profile.createdAt.timeIntervalSince1970.isFinite,
                      profile.updatedAt.timeIntervalSince1970.isFinite, Set(keys).count == addresses.count
                else { throw SpeakerProfileArchiveError.invalidProfile }
                for signature in profile.signatures {
                    guard signatureIDs.insert(signature.signatureID).inserted else {
                        throw SpeakerProfileArchiveError.duplicateIdentifier
                    }
                    try signature.validate()
                }

                guard try self.profile(id: profile.profileID) == nil else { continue }
                try insertProfile(
                    id: profile.profileID, name: name, automaticMatchingEnabled: profile.automaticMatchingEnabled,
                    createdAt: profile.createdAt, updatedAt: profile.updatedAt
                )
                for (index, address) in addresses.enumerated() {
                    let addedAt = now.addingTimeInterval(Double(index - addresses.count) / 1_000_000)
                    try insertEmailAddress(
                        profileID: profile.profileID, address: address, key: keys[index], createdAt: addedAt
                    )
                }
                for signature in profile.signatures {
                    try insertSignature(
                        profileID: profile.profileID, draft: signature.draft, copiedClipPath: nil,
                        compatibility: signature.embeddingModel == localModel ? .compatible : .needsReenrollment
                    )
                }
                imported += 1
            }
            if imported > 0 { try bumpRevision() }
            return SpeakerProfileImportResult(importedCount: imported, skippedCount: archive.profiles.count - imported)
        }
    }

    // MARK: - Private

    private func insertProfile(
        id: UUID, name: String, automaticMatchingEnabled: Bool, createdAt: Date, updatedAt: Date
    ) throws {
        let statement = try database.prepare(
            """
            INSERT INTO profiles (
                profile_id, display_name, automatic_matching_enabled, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?);
            """
        )
        try statement.bind(index: 1, text: id.uuidString)
        try statement.bind(index: 2, text: name)
        try statement.bind(index: 3, bool: automaticMatchingEnabled)
        try statement.bind(index: 4, double: createdAt.timeIntervalSince1970)
        try statement.bind(index: 5, double: updatedAt.timeIntervalSince1970)
        try statement.step()
    }

    private func insertEmailAddress(profileID: UUID, address: String, key: String, createdAt: Date) throws {
        let statement = try database.prepare(
            """
            INSERT INTO profile_emails (profile_id, address_key, address, created_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT (profile_id, address_key) DO NOTHING RETURNING 1;
            """
        )
        try statement.bind(index: 1, text: profileID.uuidString)
        try statement.bind(index: 2, text: key)
        try statement.bind(index: 3, text: address)
        try statement.bind(index: 4, double: createdAt.timeIntervalSince1970)
        guard try statement.step() else { throw SpeakerProfileEmailError.duplicateAddress }
        try statement.step()
    }

    private func insertSignature(
        profileID: UUID, draft: SpeakerSignatureDraft, copiedClipPath: String?,
        compatibility: SpeakerSignatureCompatibility
    ) throws {
        let qualityJSON = try encodeJSON(draft.qualityIndicators)
        let rangesJSON = try encodeJSON(draft.selectedTimeRanges)
        let vector = Self.encodeVector(draft.embeddingVector)
        let statement = try database.prepare(
            """
            INSERT INTO signatures (
                signature_id, profile_id, embedding_vector,
                embedding_model_id, embedding_model_revision,
                preprocessing_version, normalization_version, transform_version,
                usable_speech_duration, quality_indicators,
                enrollment_source_id, selected_time_ranges,
                retained_clip_path, confirmed_at, compatibility
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        )
        try statement.bind(index: 1, text: draft.signatureID.uuidString)
        try statement.bind(index: 2, text: profileID.uuidString)
        try statement.bind(index: 3, data: vector)
        try statement.bind(index: 4, text: draft.embeddingModel.modelID)
        try statement.bind(index: 5, text: draft.embeddingModel.revision)
        try statement.bind(index: 6, text: draft.preprocessingVersion)
        try statement.bind(index: 7, text: draft.normalizationVersion)
        try statement.bind(index: 8, text: draft.transformVersion)
        try statement.bind(index: 9, double: draft.usableSpeechDuration)
        try statement.bind(index: 10, text: qualityJSON)
        try statement.bind(index: 11, text: draft.enrollmentSourceID)
        try statement.bind(index: 12, text: rangesJSON)
        try statement.bind(index: 13, optionalText: copiedClipPath)
        try statement.bind(index: 14, double: draft.confirmedAt.timeIntervalSince1970)
        try statement.bind(index: 15, text: compatibility.rawValue)
        try statement.step()
    }

    private func requireEmailProfile(_ profileID: UUID) throws {
        let statement = try database.prepare("SELECT 1 FROM profiles WHERE profile_id = ?;")
        try statement.bind(index: 1, text: profileID.uuidString)
        guard try statement.step() else {
            throw SpeakerProfileStoreError.profileNotFound(profileID)
        }
    }

    private static func validatedEmailAddress(_ input: String) throws -> String {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = address.unicodeScalars.split(separator: "@", omittingEmptySubsequences: false)
        let invalidCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard address.count <= 254,
              parts.count == 2,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              address.rangeOfCharacter(from: invalidCharacters) == nil
        else {
            throw SpeakerProfileEmailError.invalidAddress
        }
        return address
    }

    private func requiredProfile(_ profileID: UUID) throws -> SpeakerProfile {
        guard let profile = try loadProfiles(profileID: profileID).first else {
            throw SpeakerProfileStoreError.profileNotFound(profileID)
        }
        return profile
    }

    private func mutateProfile(
        profileID: UUID,
        sql: String,
        bind: (SQLiteStatement) throws -> Void
    ) throws {
        _ = try requiredProfile(profileID)
        try database.transaction {
            let statement = try database.prepare(sql)
            try bind(statement)
            try statement.step()
            try bumpRevision()
        }
    }

    private func touchProfile(profileID: UUID) throws {
        let statement = try database.prepare(
            "UPDATE profiles SET updated_at = ? WHERE profile_id = ?;"
        )
        try statement.bind(index: 1, double: Date().timeIntervalSince1970)
        try statement.bind(index: 2, text: profileID.uuidString)
        try statement.step()
    }

    private func loadRevision() throws -> SpeakerLibraryRevision {
        let statement = try database.prepare("SELECT revision FROM library_meta WHERE id = 1;")
        guard try statement.step() else {
            throw SpeakerProfileStoreError.sqlite("library_meta is missing")
        }
        return SpeakerLibraryRevision(sequence: statement.int64(at: 0))
    }

    private func bumpRevision() throws {
        try database.execute("UPDATE library_meta SET revision = revision + 1 WHERE id = 1;")
    }

    private func loadCurrentEmbeddingModel() throws -> SpeakerEmbeddingModelIdentity? {
        let statement = try database.prepare(
            """
            SELECT current_embedding_model_id, current_embedding_model_revision
            FROM library_meta WHERE id = 1;
            """
        )
        guard try statement.step() else { return nil }
        guard let modelID = statement.optionalString(at: 0),
              let revision = statement.optionalString(at: 1)
        else {
            return nil
        }
        return SpeakerEmbeddingModelIdentity(modelID: modelID, revision: revision)
    }

    private func compatibility(
        for model: SpeakerEmbeddingModelIdentity
    ) throws -> SpeakerSignatureCompatibility {
        guard let current = try loadCurrentEmbeddingModel() else {
            return .compatible
        }
        return current == model ? .compatible : .needsReenrollment
    }

    private func loadProfiles(profileID: UUID?) throws -> [SpeakerProfile] {
        let statement: SQLiteStatement
        if let profileID {
            statement = try database.prepare(
                """
                SELECT profile_id, display_name, automatic_matching_enabled, created_at, updated_at
                FROM profiles
                WHERE profile_id = ?
                ORDER BY created_at, profile_id;
                """
            )
            try statement.bind(index: 1, text: profileID.uuidString)
        } else {
            statement = try database.prepare(
                """
                SELECT profile_id, display_name, automatic_matching_enabled, created_at, updated_at
                FROM profiles
                ORDER BY created_at, profile_id;
                """
            )
        }

        var profiles: [SpeakerProfile] = []
        while try statement.step() {
            let id = try uuid(statement.string(at: 0), field: "profile_id")
            profiles.append(
                SpeakerProfile(
                    profileID: id,
                    displayName: statement.string(at: 1),
                    automaticMatchingEnabled: statement.bool(at: 2),
                    signatures: [],
                    createdAt: Date(timeIntervalSince1970: statement.double(at: 3)),
                    updatedAt: Date(timeIntervalSince1970: statement.double(at: 4))
                )
            )
        }

        let signaturesByProfile = try loadSignatures(profileID: profileID)
        return profiles.map { profile in
            SpeakerProfile(
                profileID: profile.profileID,
                displayName: profile.displayName,
                automaticMatchingEnabled: profile.automaticMatchingEnabled,
                signatures: signaturesByProfile[profile.profileID] ?? [],
                createdAt: profile.createdAt,
                updatedAt: profile.updatedAt
            )
        }
    }

    private func loadSignatures(profileID: UUID?) throws -> [UUID: [SpeakerSignature]] {
        let statement: SQLiteStatement
        if let profileID {
            statement = try database.prepare(
                """
                SELECT signature_id, profile_id, embedding_vector,
                    embedding_model_id, embedding_model_revision,
                    preprocessing_version, normalization_version, transform_version,
                    usable_speech_duration, quality_indicators,
                    enrollment_source_id, selected_time_ranges,
                    retained_clip_path, confirmed_at, compatibility
                FROM signatures
                WHERE profile_id = ?
                ORDER BY confirmed_at, signature_id;
                """
            )
            try statement.bind(index: 1, text: profileID.uuidString)
        } else {
            statement = try database.prepare(
                """
                SELECT signature_id, profile_id, embedding_vector,
                    embedding_model_id, embedding_model_revision,
                    preprocessing_version, normalization_version, transform_version,
                    usable_speech_duration, quality_indicators,
                    enrollment_source_id, selected_time_ranges,
                    retained_clip_path, confirmed_at, compatibility
                FROM signatures
                ORDER BY confirmed_at, signature_id;
                """
            )
        }

        var grouped: [UUID: [SpeakerSignature]] = [:]
        while try statement.step() {
            let profileID = try uuid(statement.string(at: 1), field: "profile_id")
            let relativeClipPath = statement.optionalString(at: 12)
            let signature = SpeakerSignature(
                signatureID: try uuid(statement.string(at: 0), field: "signature_id"),
                embeddingVector: Self.decodeVector(statement.data(at: 2)),
                embeddingModel: SpeakerEmbeddingModelIdentity(
                    modelID: statement.string(at: 3),
                    revision: statement.string(at: 4)
                ),
                preprocessingVersion: statement.string(at: 5),
                normalizationVersion: statement.string(at: 6),
                transformVersion: statement.string(at: 7),
                usableSpeechDuration: statement.double(at: 8),
                qualityIndicators: try decodeJSON(statement.string(at: 9), as: SpeakerSignatureQuality.self),
                enrollmentSourceID: statement.string(at: 10),
                selectedTimeRanges: try decodeJSON(statement.string(at: 11), as: [SpeakerTimeRange].self),
                retainedClipURL: relativeClipPath.map { directoryURL.appendingPathComponent($0) },
                confirmedAt: Date(timeIntervalSince1970: statement.double(at: 13)),
                compatibility: SpeakerSignatureCompatibility(rawValue: statement.string(at: 14)) ?? .needsReenrollment
            )
            grouped[profileID, default: []].append(signature)
        }
        return grouped
    }

    private func copyClip(from sourceURL: URL, signatureID: UUID) throws -> String {
        let fileManager = FileManager.default
        let clips = directoryURL.appendingPathComponent(Self.clipsDirectoryName, isDirectory: true)
        try fileManager.createDirectory(at: clips, withIntermediateDirectories: true)
        let ext = sourceURL.pathExtension
        let filename = ext.isEmpty ? signatureID.uuidString : "\(signatureID.uuidString).\(ext)"
        let destination = clips.appendingPathComponent(filename)
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        do {
            try fileManager.copyItem(at: sourceURL, to: destination)
        } catch {
            throw SpeakerProfileStoreError.io("Could not retain enrollment clip: \(error.localizedDescription)")
        }
        return "\(Self.clipsDirectoryName)/\(filename)"
    }

    private func removeClip(relativePath: String) {
        let url = directoryURL.appendingPathComponent(relativePath)
        try? FileManager.default.removeItem(at: url)
    }

    private func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try jsonEncoder.encode(value)
        guard let text = String(data: data, encoding: .utf8) else {
            throw SpeakerProfileStoreError.io("Could not encode JSON")
        }
        return text
    }

    private func decodeJSON<T: Decodable>(_ text: String, as type: T.Type) throws -> T {
        guard let data = text.data(using: .utf8) else {
            throw SpeakerProfileStoreError.sqlite("Invalid JSON encoding")
        }
        return try jsonDecoder.decode(type, from: data)
    }

    private func uuid(_ text: String, field: String) throws -> UUID {
        guard let value = UUID(uuidString: text) else {
            throw SpeakerProfileStoreError.sqlite("Invalid UUID in \(field)")
        }
        return value
    }

    private static func normalizedDisplayName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SpeakerProfileStoreError.invalidDisplayName
        }
        return trimmed
    }

    private static func encodeVector(_ vector: [Float]) -> Data {
        vector.withUnsafeBufferPointer { buffer in
            Data(buffer: buffer)
        }
    }

    private static func decodeVector(_ data: Data) -> [Float] {
        guard data.count >= MemoryLayout<Float>.size else { return [] }
        let count = data.count / MemoryLayout<Float>.size
        return data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self).prefix(count))
        }
    }

    private static let schemaSQL = """
        CREATE TABLE IF NOT EXISTS library_meta (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            schema_version INTEGER NOT NULL,
            revision INTEGER NOT NULL,
            current_embedding_model_id TEXT,
            current_embedding_model_revision TEXT
        );
        INSERT OR IGNORE INTO library_meta (id, schema_version, revision)
        VALUES (1, 1, 0);

        CREATE TABLE IF NOT EXISTS profiles (
            profile_id TEXT PRIMARY KEY,
            display_name TEXT NOT NULL,
            automatic_matching_enabled INTEGER NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS profile_emails (
            profile_id TEXT NOT NULL REFERENCES profiles(profile_id) ON DELETE CASCADE,
            address_key TEXT NOT NULL,
            address TEXT NOT NULL,
            created_at REAL NOT NULL,
            PRIMARY KEY (profile_id, address_key)
        );
        CREATE INDEX IF NOT EXISTS profile_emails_key ON profile_emails(address_key);

        CREATE TABLE IF NOT EXISTS library_owner (
            id INTEGER PRIMARY KEY CHECK (id = 1),
            profile_id TEXT NOT NULL REFERENCES profiles(profile_id) ON DELETE CASCADE
        );

        CREATE TABLE IF NOT EXISTS signatures (
            signature_id TEXT PRIMARY KEY,
            profile_id TEXT NOT NULL REFERENCES profiles(profile_id) ON DELETE CASCADE,
            embedding_vector BLOB NOT NULL,
            embedding_model_id TEXT NOT NULL,
            embedding_model_revision TEXT NOT NULL,
            preprocessing_version TEXT NOT NULL,
            normalization_version TEXT NOT NULL,
            transform_version TEXT NOT NULL,
            usable_speech_duration REAL NOT NULL,
            quality_indicators TEXT NOT NULL,
            enrollment_source_id TEXT NOT NULL,
            selected_time_ranges TEXT NOT NULL,
            retained_clip_path TEXT,
            confirmed_at REAL NOT NULL,
            compatibility TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS signatures_profile_id ON signatures(profile_id);
        """
}
