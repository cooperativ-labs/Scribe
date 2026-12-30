import Foundation

/// Creates, resolves and renews the bookmarks Settings stores for folders the
/// person chose. The two system calls are injected so the rules for renewing a
/// stale bookmark can be tested without real security-scoped URLs.
struct FolderBookmarks: Sendable {
    /// The bookmark data to store for a folder.
    var create: @Sendable (URL) throws -> Data
    /// The folder a stored bookmark names, and whether it should be renewed.
    var resolve: @Sendable (Data) throws -> (url: URL, isStale: Bool)

    /// The folder a stored bookmark names, with the bookmark to keep for it:
    /// a renewed one when it was stale, otherwise the stored one. A folder that
    /// resolves is usable even when its bookmark cannot be renewed.
    func current(_ bookmark: Data) throws -> (url: URL, bookmark: Data) {
        let (url, isStale) = try resolve(bookmark)
        guard isStale, let renewed = try? create(url) else { return (url, bookmark) }
        return (url, renewed)
    }

    /// The folders a stored list names, in order, with the bookmark to keep for
    /// each. Entries that no longer resolve, and repeats, are dropped.
    func current(_ bookmarks: [Data]) -> (urls: [URL], bookmarks: [Data]) {
        var urls: [URL] = []
        var kept: [Data] = []
        for stored in bookmarks {
            guard let (url, bookmark) = try? current(stored), !urls.contains(url) else { continue }
            urls.append(url)
            kept.append(bookmark)
        }
        return (urls, kept)
    }
}
