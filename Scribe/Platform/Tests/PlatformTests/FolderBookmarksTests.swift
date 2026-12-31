import Foundation
import Testing
@testable import Platform

@Suite struct FolderBookmarksTests {
    private struct Unavailable: Error {}

    /// Bookmarks here are the folder's path as text. A "stale:" prefix marks
    /// one to renew and "gone:" one that no longer resolves.
    private func bookmarks(canCreate: Bool = true) -> FolderBookmarks {
        FolderBookmarks(
            create: { url in
                guard canCreate else { throw Unavailable() }
                return Data(url.path.utf8)
            },
            resolve: { data in
                let text = String(decoding: data, as: UTF8.self)
                if text.hasPrefix("gone:") { throw Unavailable() }
                let isStale = text.hasPrefix("stale:")
                return (URL(fileURLWithPath: isStale ? String(text.dropFirst(6)) : text), isStale)
            }
        )
    }

    private func data(_ texts: String...) -> [Data] { texts.map { Data($0.utf8) } }

    @Test func anUnchangedListIsReturnedAsStored() {
        let stored = data("/one", "/two")
        let result = bookmarks().current(stored)
        #expect(result.urls.map(\.path) == ["/one", "/two"])
        #expect(result.bookmarks == stored)
    }

    @Test func aStaleEntryIsRenewedEvenWhenNothingWasDropped() {
        let result = bookmarks().current(data("/one", "stale:/two"))
        #expect(result.urls.map(\.path) == ["/one", "/two"])
        #expect(result.bookmarks == data("/one", "/two"))
    }

    @Test func entriesThatAreGoneOrRepeatedAreDropped() {
        let result = bookmarks().current(data("gone:/one", "/two", "stale:/two", "/three"))
        #expect(result.urls.map(\.path) == ["/two", "/three"])
        #expect(result.bookmarks == data("/two", "/three"))
    }

    @Test func aFolderWhoseBookmarkCannotBeRenewedStaysUsable() throws {
        let stored = Data("stale:/one".utf8)
        let single = try bookmarks(canCreate: false).current(stored)
        #expect(single.url.path == "/one")
        #expect(single.bookmark == stored)
        let list = bookmarks(canCreate: false).current([stored])
        #expect(list.urls.map(\.path) == ["/one"])
        #expect(list.bookmarks == [stored])
    }

    @Test func aSingleBookmarkThatDoesNotResolveThrows() {
        #expect(throws: Unavailable.self) { try bookmarks().current(Data("gone:/one".utf8)) }
    }
}
