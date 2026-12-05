//
//  SecurityScopedBookmarkStore.swift
//  CastSnip
//
//  Remembered access to files the user picked. On the Mac these are app-scoped
//  security-scoped bookmarks (sandbox). On iPad they are plain bookmarks of Files URLs
//  (Files, iCloud Drive, Google Drive), opened with startAccessingSecurityScopedResource.
//

import Foundation

final class SecurityScopedBookmarkStore {
    static let shared = SecurityScopedBookmarkStore()

    /// Options for making a bookmark that can reopen a user-picked file later.
    static var creationOptions: URL.BookmarkCreationOptions {
        #if os(macOS)
        .withSecurityScope
        #else
        []
        #endif
    }

    /// Options for resolving such a bookmark without showing any UI.
    static var resolutionOptions: URL.BookmarkResolutionOptions {
        #if os(macOS)
        [.withSecurityScope, .withoutUI]
        #else
        [.withoutUI]
        #endif
    }

    private let defaults: UserDefaults
    private let defaultsKey = "securityScopedBookmarks"
    private var activeURLs: [URL] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func rememberAndAccess(_ url: URL) {
        if url.startAccessingSecurityScopedResource() {
            activeURLs.append(url)
        }

        do {
            let data = try url.bookmarkData(
                options: Self.creationOptions,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            var map = defaults.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
            map[url.path] = data
            defaults.set(map, forKey: defaultsKey)
        } catch {
            // Bookmarks can fail for bundle resources and test temp files.
        }
    }

    func resolveAndAccess(path: String) -> URL? {
        let map = defaults.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
        var stale = false
        if let data = map[path],
           let url = try? URL(
            resolvingBookmarkData: data,
            options: Self.resolutionOptions,
            relativeTo: nil,
            bookmarkDataIsStale: &stale
           ) {
            if url.startAccessingSecurityScopedResource() {
                activeURLs.append(url)
            }
            if stale { refresh(url, for: path) }
            return url
        }

        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        rememberAndAccess(url)
        return url
    }

    /// A stale bookmark still resolved (the file moved or was renamed): store a fresh one,
    /// under the old path (what callers look it up by) and the new one.
    private func refresh(_ url: URL, for path: String) {
        guard let data = try? url.bookmarkData(options: Self.creationOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
        else { return }
        var map = defaults.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
        map[path] = data
        map[url.path] = data
        defaults.set(map, forKey: defaultsKey)
    }

    func stopAll() {
        for url in activeURLs {
            url.stopAccessingSecurityScopedResource()
        }
        activeURLs.removeAll()
    }
}
