//
//  PageSnapshot.swift
//  CastSnip
//
//  The "Page" chapter art candidate: a snapshot of the article page itself, for pages whose
//  picture is the page (text-only pages, tables, script-built sites), which is the manual fallback
//  of a square screenshot of the article. An offscreen WKWebView (no cookies or storage kept,
//  media muted) loads the chapter's link, waits for scripts to settle, and snapshots from the
//  article's headline down.
//

import AppKit
import WebKit

/// A snapshot of a web page: `image` is the captured region (the original for re-cropping) and
/// `square` the part of it (pixels, top-left origin) used as the candidate's square.
struct PageSnapshot: @unchecked Sendable {   // CGImage is immutable
    var image: CGImage
    var square: CGRect
}

@MainActor
protocol PageSnapshotting: AnyObject {
    func snapshot(_ url: URL) async throws -> PageSnapshot
}

enum PageSnapshotError: Error, LocalizedError {
    case timedOut, failed(String), empty

    var errorDescription: String? {
        switch self {
        case .timedOut: "The page took too long to load"
        case .failed(let why): "The page couldn't be loaded (\(why))"
        case .empty: "The page snapshot was empty"
        }
    }
}

/// Snapshots pages with an offscreen WKWebView, one at a time.
@MainActor
final class WebPageSnapshotter: NSObject, PageSnapshotting, WKNavigationDelegate {
    /// CSS pixels: a desktop-width layout (captured at the screen's scale).
    var viewportWidth: CGFloat = 1000
    var captureHeight: CGFloat = 1300
    var loadTimeout: TimeInterval = 20
    /// Time for script-built pages to render after the load finishes.
    var settle: TimeInterval = 1.5

    private var finished: CheckedContinuation<Void, Error>?
    private var busy = false

    func snapshot(_ url: URL) async throws -> PageSnapshot {
        while busy { try await Task.sleep(nanoseconds: 100_000_000) }
        busy = true
        defer { busy = false }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = .all
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: viewportWidth, height: 3000), configuration: config)
        web.navigationDelegate = self
        defer { web.stopLoading(); web.navigationDelegate = nil }

        let timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((self?.loadTimeout ?? 20) * 1e9))
            self?.finish(.failure(PageSnapshotError.timedOut))
        }
        defer { timeout.cancel() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            finished = c
            web.load(URLRequest(url: url, timeoutInterval: loadTimeout))
        }
        try await Task.sleep(nanoseconds: UInt64(settle * 1e9))

        // From a little above the headline (or the article/main element), else the top.
        let js = """
            (() => { const el = document.querySelector('article h1, main h1, h1') || document.querySelector('article, main');
                     if (!el) return 0; const r = el.getBoundingClientRect(); return Math.max(0, r.top + window.scrollY - 24); })()
            """
        let top = (try? await web.evaluateJavaScript(js) as? Double) ?? 0
        let height = (try? await web.evaluateJavaScript("document.documentElement.scrollHeight") as? Double) ?? 3000
        let y = max(0, min(top, max(0, height - Double(viewportWidth))))
        if CGFloat(y) + captureHeight > web.frame.height {
            web.frame.size.height = CGFloat(y) + captureHeight
        }
        let shot = WKSnapshotConfiguration()
        shot.rect = CGRect(x: 0, y: CGFloat(y), width: viewportWidth, height: captureHeight)
        shot.snapshotWidth = NSNumber(value: Double(viewportWidth))   // points: 2x pixels on a Retina screen
        shot.afterScreenUpdates = true
        let image = try await web.takeSnapshot(configuration: shot)
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil), cg.width > 0 else { throw PageSnapshotError.empty }
        return PageSnapshot(image: cg, square: CGRect(x: 0, y: 0, width: cg.width, height: min(cg.width, cg.height)))
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let c = finished else { return }
        finished = nil
        c.resume(with: result)
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated { finish(.success(())) }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { finish(.failure(PageSnapshotError.failed(error.localizedDescription))) }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { finish(.failure(PageSnapshotError.failed(error.localizedDescription))) }
    }
}
