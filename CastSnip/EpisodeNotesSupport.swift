//
//  EpisodeNotesSupport.swift
//  CastSnip
//
//  Episode notes support for both windows: fetching linked articles' page titles, and
//  how a chapter title option looks (the options come from AutoEditChapters'
//  ChapterTitleOptionsBuilder).
//

import AutoEditChapters
import AutoEditKit
import AutoEditTitles
import FileProvider
import Foundation
import Observation

/// Notes already in CastSnip's own Documents folder, available without the Files picker.
@MainActor
@Observable
final class LocalNotesFiles {
    static let shared = LocalNotesFiles()
    private(set) var files: [URL] = []

    func reload() async {
        let found = await Task.detached(priority: .utility) {
            Self.recent(in: .documentsDirectory)
        }.value
        if !Task.isCancelled { files = found }
    }

    nonisolated static func recent(in documents: URL) -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey]
        let folders = [documents, documents.appendingPathComponent("Imported", isDirectory: true)]
        let files = folders.flatMap { folder in
            (try? FileManager.default.contentsOfDirectory(at: folder.resolvingSymlinksInPath(),
                                                          includingPropertiesForKeys: Array(keys),
                                                          options: [.skipsHiddenFiles])) ?? []
        }
        let notes = files.compactMap { url -> (url: URL, modified: Date)? in
            let ext = url.pathExtension.lowercased()
            guard EpisodeNotes.fileExtensions.contains(ext) || ext == "pdf",
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { return nil }
            return (url, values.contentModificationDate ?? .distantPast)
        }
        return Array(notes.sorted {
            $0.modified != $1.modified ? $0.modified > $1.modified : $0.url.path < $1.url.path
        }.prefix(5).map { $0.url })
    }
}

enum GoogleDocNotes {
    typealias Transport = @Sendable (URL) async throws -> (Data, HTTPURLResponse)
    static let maxBytes = 10_000_000

    enum FetchError: LocalizedError {
        case privateOrMissing, connection, tooLarge, invalidResponse

        var errorDescription: String? {
            switch self {
            case .privateOrMissing: "This Google Doc is private or missing. Share it with anyone who has the link, or download a copy."
            case .connection: "Couldn't connect to Google Docs. Check your internet connection and try again."
            case .tooLarge: "The Google Doc is larger than 10 MB."
            case .invalidResponse: "Google Docs didn't return a Markdown or plain-text document."
            }
        }
    }

    static func fetch(_ link: EpisodeNotes.GoogleDocLink, fileName: String, transport: Transport) async throws -> EpisodeNotes {
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport(link.exportURL)
        } catch let error as URLError {
            try Task.checkCancellation()
            if error.code == .userAuthenticationRequired || error.code == .userCancelledAuthentication {
                throw FetchError.privateOrMissing
            }
            throw FetchError.connection
        }
        try Task.checkCancellation()
        try validate(response)
        guard data.count <= maxBytes else { throw FetchError.tooLarge }
        if EpisodeNotes.startsWithHTML(data) { throw FetchError.privateOrMissing }
        guard ["text/markdown", "text/x-markdown", "text/plain"].contains(response.mimeType?.lowercased() ?? ""),
              !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            throw FetchError.invalidResponse
        }
        let notes = EpisodeNotes.parse(markdown: text, fileName: fileName, sha256: EpisodeNotes.sha256(data))
        guard !notes.topics.isEmpty else { throw EpisodeNotes.LoadError.empty(fileName) }
        return notes
    }

    static func download(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config, delegate: ExportDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue("text/markdown, text/plain", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw FetchError.invalidResponse }
        try validate(http)
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxBytes else { throw FetchError.tooLarge }
            data.append(byte)
        }
        return (data, http)
    }

    private static func validate(_ response: HTTPURLResponse) throws {
        let redirect = response.value(forHTTPHeaderField: "Location")
            .flatMap { URL(string: $0, relativeTo: response.url)?.absoluteURL }
        if [401, 403, 404].contains(response.statusCode) || isSignIn(response.url)
            || ((300..<400).contains(response.statusCode) && isSignIn(redirect))
            || ["text/html", "application/xhtml+xml"].contains(response.mimeType?.lowercased() ?? "") {
            throw FetchError.privateOrMissing
        }
        guard response.statusCode == 200, allowsRedirect(to: response.url) else { throw FetchError.invalidResponse }
        guard response.expectedContentLength <= Int64(maxBytes) else { throw FetchError.tooLarge }
    }

    static func allowsRedirect(to url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, !isSignIn(url),
              let host = url.host?.lowercased() else { return false }
        return ["google.com", "googleusercontent.com"].contains { host == $0 || host.hasSuffix("." + $0) }
    }

    private static func isSignIn(_ url: URL?) -> Bool {
        url?.host?.lowercased() == "accounts.google.com"
    }

    private final class ExportDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            allowsRedirect(to: request.url) ? request : nil
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            let serverTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            return (serverTrust ? .performDefaultHandling : .rejectProtectionSpace, nil)
        }
    }
}

enum PickedEpisodeNotes {
    @MainActor
    static func load(_ url: URL, transport: GoogleDocNotes.Transport, onFetch: () -> Void) async throws -> EpisodeNotes {
        let data = try await Task.detached(priority: .userInitiated) { try read(url) }.value
        try Task.checkCancellation()
        do {
            return try EpisodeNotes.load(data, fileName: url.lastPathComponent)
        } catch EpisodeNotes.LoadError.googleDoc(let link) {
            onFetch()
            return try await GoogleDocNotes.fetch(link, fileName: url.lastPathComponent, transport: transport)
        }
    }

    static func read(_ url: URL, readFile: (URL, String) throws -> Data = EpisodeNotes.readFile) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readable in
            result = Result { try readFile(readable, name) }
        }
        do {
            if let coordinationError { throw coordinationError }
            guard let result else { throw EpisodeNotes.LoadError.unreadable(.init(name: name)) }
            return try result.get()
        } catch {
            let loadError = error as? EpisodeNotes.LoadError
            var cause: NSError? = error as NSError
            if case .unreadable(_, let underlying) = loadError { cause = underlying.map { $0 as NSError } }
            if isConnectionError(cause) { throw GoogleDocNotes.FetchError.connection }
            throw loadError ?? .unreadable(.init(name: name), underlying: error)
        }
    }

    private static func isConnectionError(_ error: NSError?) -> Bool {
        var cause = error
        while let current = cause {
            switch current.domain {
            case NSURLErrorDomain:
                let code = URLError.Code(rawValue: current.code)
                if [.notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
                    .dnsLookupFailed, .timedOut, .dataNotAllowed].contains(code) { return true }
            case NSFileProviderErrorDomain:
                if current.code == NSFileProviderError.Code.serverUnreachable.rawValue { return true }
            case NSPOSIXErrorDomain:
                let code = POSIXErrorCode(rawValue: Int32(clamping: current.code))
                if [.ENETDOWN, .ENETUNREACH, .ENOTCONN, .EHOSTUNREACH].contains(code) { return true }
            default:
                break
            }
            cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}

/// How a title option looks in either window (the options themselves come from
/// AutoEditChapters' `ChapterTitleOptionsBuilder`, shared by both).
extension ChapterTitleOption {
    var icon: String {
        switch source {
        case .topic: "list.bullet.rectangle"
        case .article: "doc.richtext"
        case .articleFull: "doc.plaintext"
        case .spoken: "quote.bubble"
        case .generated: "sparkles"
        }
    }

    var help: String {
        switch source {
        case .topic: full.map { "A short version of the topic heading “\($0)”" } ?? "The matched topic's heading in the episode notes"
        case .article: full.map { "A short version of the linked article's title \u{201C}\($0)\u{201D}" } ?? "The linked article's page title"
        case .articleFull: "The linked article's full page title (without dates or the site's name)"
        case .spoken: "Said in this chapter (an episode-title-style phrase)"
        case .generated: "Suggested from the words in this chapter"
        }
    }
}

/// Linked articles' page titles (`og:title`, else `twitter:title`, else `<title>`, cleaned
/// by `ArticleTitleShortener.clean`) and descriptions. Fetched only when asked (or when
/// notes are attached), with no cookies, cache or identifying headers beyond a generic
/// User-Agent.
enum ArticleTitles {
    nonisolated static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieAcceptPolicy = .never
        c.httpShouldSetCookies = false
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 15
        c.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            "Accept": "text/html,application/xhtml+xml",
        ]
        return URLSession(configuration: c)
    }()

    /// The page's cleaned title and its description.
    nonisolated static func fetch(_ url: URL) async -> ArticlePage? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        guard let (bytes, response) = try? await session.bytes(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        if let type = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(), !type.contains("html") { return nil }
        var data = Data()
        do {
            for try await b in bytes {
                data.append(b)
                if data.count >= 400_000 { break }       // the head is enough
            }
        } catch { if data.isEmpty { return nil } }
        return page(fromHTML: String(decoding: data, as: UTF8.self), host: url.host)
    }

    /// Title (cleaned) and description; nil without a title.
    nonisolated static func page(fromHTML html: String, host: String? = nil) -> ArticlePage? {
        var p = ArticlePage(html: html)
        guard let raw = p.title else { return nil }
        let t = ArticleTitleShortener.clean(raw, host: host)
        guard !t.isEmpty else { return nil }
        p.title = t
        return p
    }

    nonisolated static func title(fromHTML html: String) -> String? { page(fromHTML: html)?.title }

    /// No dates, news-desk prefixes, site name, CVE lists or trailing punctuation.
    nonisolated static func clean(_ title: String) -> String { ArticleTitleShortener.clean(title) }
}
