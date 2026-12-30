import Foundation

/// The rules for the email addresses that link calendar invitees to speaker
/// profiles.
public enum EmailAddress {
    /// The trimmed address as typed, or nil when it cannot be an address.
    public static func validated(_ input: String) -> String? {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = address.unicodeScalars.split(separator: "@", omittingEmptySubsequences: false)
        let invalidCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        guard address.count <= 254,
              parts.count == 2,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              address.rangeOfCharacter(from: invalidCharacters) == nil
        else { return nil }
        return address
    }

    /// The form two spellings of one address share. The speaker library stores
    /// it as part of a primary key, so its bytes must never change.
    public static func key(_ address: String) -> String {
        address.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .precomposedStringWithCanonicalMapping
    }
}
