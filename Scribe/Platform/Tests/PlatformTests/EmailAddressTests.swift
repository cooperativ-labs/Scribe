import Foundation
import Testing
@testable import Platform

@Suite struct EmailAddressTests {
    /// The key is a persisted primary key, so these compare bytes: `==` on
    /// strings would accept a decomposed spelling as equal.
    @Test(arguments: [
        ("ana@example.com", "ana@example.com"),
        (" \t Ana.W+Work@Example.COM\r\n", "ana.w+work@example.com"),
        ("JOSE\u{301}@Example.com", "jos\u{E9}@example.com"),
        ("JOS\u{C9}@example.com", "jos\u{E9}@example.com"),
        ("\u{212B}sa@example.com", "\u{E5}sa@example.com"),
        ("STRASSE.\u{DF}@example.com", "strasse.\u{DF}@example.com"),
        ("\u{FB01}@example.com", "\u{FB01}@example.com"),
        ("\u{3A3}\u{3A3}@example.com", "\u{3C3}\u{3C3}@example.com"),
        ("", ""),
        (" not an address ", "not an address"),
    ])
    func keyBytesArePinned(address: String, key: String) {
        #expect(Array(EmailAddress.key(address).utf8) == Array(key.utf8))
        #expect(Array(EmailAddress.key(key).utf8) == Array(key.utf8))
    }

    @Test func validationTrimsAndKeepsTheSpelling() {
        #expect(EmailAddress.validated(" Ana.W+Work@Example.com\n") == "Ana.W+Work@Example.com")
        #expect(EmailAddress.validated(String(repeating: "a", count: 242) + "@example.com") != nil)
    }

    @Test(arguments: [
        "", "example.com", "@example.com", "ana@", "ana@@example.com",
        "ana @example.com", "ana@exam\nple.com", "ana@example.com\u{0}",
        String(repeating: "a", count: 243) + "@example.com",
    ])
    func unusableAddressesAreRejectedHereAndForInvitees(address: String) {
        #expect(EmailAddress.validated(address) == nil)
        #expect(CalendarInvitee(address: address).address == nil)
    }
}
