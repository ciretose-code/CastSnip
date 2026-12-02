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
import Foundation

/// How a title option looks in either window (the options themselves come from
/// AutoEditChapters' `ChapterTitleOptionsBuilder`, shared by both).
extension ChapterTitleOption {
    var icon: String {
        switch source {
        case .topic: "list.bullet.rectangle"
        case .article: "doc.richtext"
        case .articleFull: "doc.plaintext"
        case .spoken: "quote.bubble"
        }
    }

    var help: String {
        switch source {
        case .topic: "The matched topic's heading in the episode notes"
        case .article: full.map { "A short version of the linked article's title \u{201C}\($0)\u{201D}" } ?? "The linked article's page title"
        case .articleFull: "The linked article's full page title (without dates or the site's name)"
        case .spoken: "Said in this chapter (an episode-title-style phrase)"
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
