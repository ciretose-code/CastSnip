import CoreGraphics
import Foundation

/// One suggested chapter image: the downloaded original (kept so it can be re-cropped) and its square.
public struct ArtCandidate: Sendable, Codable {
    /// `page`: a snapshot of the article page itself (text-only and script-built pages), made by the app.
    /// `dropped`: the user's own image, dropped or pasted onto the strip (typically made in the Gemini
    /// app or ChatGPT from the copied prompt). Older caches never contain it, so they still decode.
    public enum Origin: String, Codable, Sendable { case primary, secondary, generated, page, dropped }

    public var rank: Int
    public var origin: Origin
    /// The article page it came from (nil for generated art).
    public var pageURL: URL?
    public var imageURL: URL?
    public var source: ArticlePage.Image.Source?
    public var alt: String?
    public var width: Int
    public var height: Int
    /// "jpg", "png", "webp", … of `original`.
    public var originalExtension: String
    public var plan: SquareCropper.Plan?
    /// Generated art only: which model made it, and the prompt (never a key).
    public var generator: String?
    public var prompt: String?

    public var original = Data()
    /// The square JPEG.
    public var square = Data()

    enum CodingKeys: String, CodingKey {
        case rank, origin, pageURL, imageURL, source, alt, width, height, originalExtension, plan, generator, prompt
    }

    public init(rank: Int, origin: Origin, pageURL: URL?, imageURL: URL?, source: ArticlePage.Image.Source?, alt: String?,
                width: Int, height: Int, originalExtension: String, plan: SquareCropper.Plan?, original: Data, square: Data,
                generator: String? = nil, prompt: String? = nil) {
        self.rank = rank; self.origin = origin; self.pageURL = pageURL; self.imageURL = imageURL; self.source = source
        self.alt = alt; self.width = width; self.height = height; self.originalExtension = originalExtension; self.plan = plan
        self.original = original; self.square = square; self.generator = generator; self.prompt = prompt
    }

    /// Write `NN-square.jpg` and `NN-original.<ext>` into `folder`; returns the square's URL.
    @discardableResult
    public func write(to folder: URL, prefix: String? = nil) throws -> URL {
        let p = prefix ?? String(format: "%02d", rank)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sq = folder.appendingPathComponent("\(p)-square.jpg")
        try square.write(to: sq)
        if !original.isEmpty { try original.write(to: folder.appendingPathComponent("\(p)-original.\(originalExtension)")) }
        return sq
    }
}

/// Finds, downloads, deduplicates, ranks and square-crops chapter art candidates for a chapter's
/// primary article link and its topic's secondary links.
///
/// Ranking follows the order an editor checks by hand: the primary article's lead image first, then the lead image of
/// each secondary link, then the primary article's other images, then the secondaries' others.
public struct ChapterArtFinder: Sendable {
    public var fetcher: any HTTPFetching
    public var cropper = SquareCropper()
    /// Images downloaded (after rejection) per page.
    public var perPage = 4
    /// Download attempts per page (rejected or failed downloads count).
    public var attemptsPerPage = 8
    /// Extreme panoramas and strips aren't usable as square art.
    public var maxAspect = 3.0
    /// dHash distance at or below which two images are the same picture.
    public var duplicateDistance = 8

    public init(fetcher: any HTTPFetching = PoliteFetcher()) { self.fetcher = fetcher }

    public struct PageResult: Sendable {
        public var url: URL
        public var page: ArticlePage?
        public var error: String?
    }

    public struct Result: Sendable {
        public var candidates: [ArtCandidate]
        public var pages: [PageResult]
        /// Text for a generation prompt: the primary page's description, if any.
        public var description: String? { pages.first?.page?.description }
    }

    static let htmlAccept = "text/html,application/xhtml+xml;q=0.9,*/*;q=0.5"
    static let imageAccept = "image/avif,image/webp,image/jpeg,image/png,image/*;q=0.8"

    /// Fetch and parse one page. A URL that serves an image directly becomes a one-image page.
    public func page(_ url: URL) async throws -> ArticlePage {
        let (data, response) = try await fetcher.get(url, accept: Self.htmlAccept)
        if let type = response.value(forHTTPHeaderField: "Content-Type")?.lowercased(), type.hasPrefix("image/") {
            return ArticlePage(url: url, images: [.init(url: url, source: .page, score: 10, position: 0)])
        }
        let html = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return ArticlePage(html: html, url: response.url ?? url)
    }

    struct Downloaded {
        var image: ArticlePage.Image
        var data: Data
        var cg: CGImage
        var hash: UInt64
    }

    /// Download a page's best images (in page rank order), dropping undecodable, small, extreme or duplicate ones.
    func download(_ page: ArticlePage) async -> [Downloaded] {
        var out: [Downloaded] = []
        for img in page.images.prefix(attemptsPerPage) {
            if out.count >= perPage { break }
            var got: (Data, CGImage)?
            for url in [ArticleImageExtractor.upsized(img.url), img.url, img.fallback].compactMap({ $0 }) {
                guard let (data, _) = try? await fetcher.get(url, accept: Self.imageAccept), let cg = ArtImage.decode(data) else { continue }
                let w = cg.width, h = cg.height
                guard min(w, h) >= cropper.minimumSourceSide, Double(max(w, h)) / Double(min(w, h)) <= maxAspect else { continue }
                got = (data, cg)
                break
            }
            guard let (data, cg) = got else { continue }
            let w = cg.width, h = cg.height
            let hash = ImageSimilarity.dHash(cg)
            if let i = out.firstIndex(where: { ImageSimilarity.hamming($0.hash, hash) <= duplicateDistance }) {
                if w * h > out[i].cg.width * out[i].cg.height { out[i].data = data; out[i].cg = cg }   // same picture, bigger copy
                continue
            }
            out.append(.init(image: img, data: data, cg: cg, hash: hash))
        }
        return out
    }

    /// Candidates for one chapter, best first, at most `limit`.
    public func candidates(primary: URL?, secondary: [URL] = [], limit: Int = 6) async -> Result {
        let urls = (primary.map { [$0] } ?? []) + secondary.filter { $0 != primary }
        var pages = [PageResult?](repeating: nil, count: urls.count)
        var downloads = [[Downloaded]](repeating: [], count: urls.count)
        await withTaskGroup(of: (Int, PageResult, [Downloaded]).self) { group in
            for (i, url) in urls.enumerated() {
                group.addTask {
                    do {
                        let p = try await page(url)
                        return (i, PageResult(url: url, page: p), await download(p))
                    } catch {
                        return (i, PageResult(url: url, page: nil, error: error.localizedDescription), [])
                    }
                }
            }
            for await (i, result, d) in group { pages[i] = result; downloads[i] = d }
        }

        // Interleave: each page's first image (primary first), then the rest in the same order.
        var order: [(page: Int, item: Downloaded)] = []
        let depth = downloads.map(\.count).max() ?? 0
        for k in 0..<depth {
            for (i, d) in downloads.enumerated() where k < d.count { order.append((i, d[k])) }
        }
        var kept: [(page: Int, item: Downloaded)] = []
        for o in order where !kept.contains(where: { ImageSimilarity.hamming($0.item.hash, o.item.hash) <= duplicateDistance }) {
            kept.append(o)
        }
        var out: [ArtCandidate] = []
        for (page, d) in kept.prefix(limit) {
            guard let (jpeg, plan) = try? await cropper.square(d.cg) else { continue }
            out.append(ArtCandidate(rank: out.count + 1, origin: page == 0 && primary != nil ? .primary : .secondary,
                                    pageURL: urls[page], imageURL: d.image.url, source: d.image.source, alt: d.image.alt,
                                    width: d.cg.width, height: d.cg.height, originalExtension: ArtImage.fileExtension(d.data),
                                    plan: plan, original: d.data, square: jpeg))
        }
        return Result(candidates: out, pages: pages.compactMap { $0 })
    }
}
