import Foundation

/// Image candidates found in an article page's HTML, before anything is downloaded.
///
/// A readability-style pass: a light tag scanner tracks which containers each `<img>` sits in
/// (article / main / figure / content-like classes count for it; nav / header / footer / aside /
/// sidebar / promo / comment / author classes count against it), takes the largest `srcset` entry,
/// honours lazy-load attributes, and drops logos, icons, avatars, tracking pixels and ads by URL,
/// attributes and declared size. `og:image` / `twitter:image` usually name the article's primary
/// image, so they lead the ranking unless they look like a site-wide default.
public struct ArticlePage: Sendable, Equatable {
    public struct Image: Sendable, Equatable, Codable {
        public enum Source: String, Sendable, Codable { case openGraph, twitter, linkImage, jsonLD, article, page }
        public var url: URL
        public var source: Source
        /// Declared size from attributes or srcset (`nil` when unknown); the download decides.
        public var width: Int?
        public var height: Int?
        public var alt: String?
        /// Higher is better; candidates are sorted by it.
        public var score: Double
        /// Order of first appearance in the document (meta tags come first).
        public var position: Int
        /// Another copy of the same picture to try if `url` fails or is too small (the share card
        /// when `url` is the article's own copy).
        public var fallback: URL?

        public init(url: URL, source: Source, width: Int? = nil, height: Int? = nil, alt: String? = nil, score: Double, position: Int, fallback: URL? = nil) {
            self.url = url; self.source = source; self.width = width; self.height = height; self.alt = alt
            self.score = score; self.position = position; self.fallback = fallback
        }
    }

    public var url: URL
    public var title: String?
    public var description: String?
    public var siteName: String?
    /// Ranked best first, deduplicated.
    public var images: [Image]

    public init(url: URL, title: String? = nil, description: String? = nil, siteName: String? = nil, images: [Image]) {
        self.url = url; self.title = title; self.description = description; self.siteName = siteName; self.images = images
    }

    public init(html: String, url: URL) {
        self = ArticleImageExtractor.parse(html: html, url: url)
    }
}

enum ArticleImageExtractor {
    // MARK: Rejection

    /// URL or attribute words that mark site furniture rather than article images.
    /// Ad / tracking markers matched as substrings of the whole URL (host included): these are network
    /// hosts and fixed path fragments, not words that appear in article image names.
    static let junkSubstrings = ["blank.", "tracking", "tracker", "beacon", "loading.", "doubleclick", "googlesyndication",
                                 "adservice", "adserver", "/ads/", "/ad/", "banner-ad", "facebook.com/tr", "analytics",
                                 "profile-pic", "share-", "apple-touch", "1x1", "transparent.", "data:image", "scorecardresearch",
                                 "quantserve", "chartbeat", "omtrdc", "bat.bing", "pinterest.com/v3", "linkedin.com/px", "t.co/i/adsct"]
    /// Site-furniture words matched only as whole words (or plurals) of the image's path and its classes, never inside
    /// longer words ("silicon", "authority") or the host. `junkSuffixWords` also match as the end of a compound ("sitelogo").
    static let junkWords: Set<String> = ["logo", "icon", "favicon", "avatar", "gravatar", "sprite", "pixel", "spacer", "badge", "emoji",
                                         "button", "placeholder", "advert", "sponsor", "author", "headshot", "social", "newsletter",
                                         "subscribe", "wordmark", "masthead"]
    static let junkSuffixWords = ["logo", "avatar", "sprite"]
    /// Words in an og:image URL that mean it's the site's default share card, not this article's image.
    static let defaultShareWords = ["default", "fallback", "og-image", "ogimage", "share-image", "social-card", "site-image",
                                    "logo", "brand"]

    /// Whether `text` holds one of `words` as a whole word (or its plural), or ends a compound with one of `suffixWords`
    /// ("sitelogo", "sitelogos"). Never matches inside a longer word ("silicon", "authority").
    static func hasJunkWord(_ text: String, words: Set<String> = junkWords, suffixWords: [String] = junkSuffixWords) -> Bool {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { t in
            let t = String(t)
            return words.contains(t) || (t.hasSuffix("s") && words.contains(String(t.dropLast())))
                || suffixWords.contains(where: { t.hasSuffix($0) || t.hasSuffix($0 + "s") })
        }
    }

    static func isJunk(_ url: URL, alt: String?, classes: String) -> Bool {
        let s = (url.absoluteString + " " + classes).lowercased()
        if junkSubstrings.contains(where: { s.contains($0) }) { return true }
        if hasJunkWord(url.path + " " + classes) { return true }
        let ext = url.pathExtension.lowercased()
        if ["svg", "gif", "ico"].contains(ext) { return true }   // logos, spinners, icons; CGImage can't decode SVG
        // Alt text is prose: whole words only ("Silicon Valley chips" is not an icon).
        if let alt, hasJunkWord(alt, words: ["logo", "avatar", "icon", "author"], suffixWords: []) { return true }
        return false
    }

    // MARK: Parsing

    struct Tag {
        var name: String
        var attrs: [String: String]
        var closing: Bool
        var selfClosing: Bool
    }

    /// Containers whose class / id / role say "this is the article".
    static let contentWords = ["article", "content", "post", "entry", "story", "body", "main", "hero", "featured", "lead", "figure"]
    /// Containers whose class / id say "this is site furniture".
    static let furnitureWords = ["nav", "menu", "header", "footer", "sidebar", "aside", "related", "recommend", "promo",
                                 "advert", "ads", "sponsor", "comment", "share", "social", "newsletter", "subscribe",
                                 "author", "byline", "avatar", "logo", "widget", "popular", "trending", "more-", "outbrain",
                                 "taboola", "cookie", "banner", "teaser", "card-list", "most-read", "latest", "below", "resources",
                                 "webinar", "partner", "native", "deal", "upsell", "paywall", "signup", "footer"]

    static func words(_ s: String) -> [String] {
        s.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "-" }).map(String.init)
    }

    static func matches(_ attrs: [String: String], _ list: [String]) -> Bool {
        let text = [attrs["class"], attrs["id"], attrs["role"], attrs["itemprop"]].compactMap { $0 }.joined(separator: " ").lowercased()
        if text.isEmpty { return false }
        return words(text).contains { w in list.contains { w == $0 || w.hasPrefix($0 + "-") || w.hasSuffix("-" + $0) || w.hasPrefix($0 + "_") } }
    }

    static func parse(html: String, url: URL) -> ArticlePage {
        var metas: [String: String] = [:]
        var images: [ArticlePage.Image] = []
        var position = 0
        var title: String?
        var jsonLD: [String] = []

        // Container stack: (tag name, weight); weights sum to the context score of an image.
        var stack: [(name: String, weight: Double)] = []
        let containerTags: Set<String> = ["article", "main", "figure", "header", "footer", "nav", "aside", "section", "div",
                                          "picture", "noscript", "span", "a", "p", "ul", "li", "form", "body"]
        var pendingPicture: [(url: URL, w: Int?)] = []
        var inTitle = false
        var titleText = ""
        var articlesSeen = 0
        var inScriptLD = false
        var scriptText = ""

        func absolute(_ s: String?) -> URL? {
            guard var s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty, !s.hasPrefix("data:") else { return nil }
            s = decodeEntities(s)
            if s.hasPrefix("//") { s = (url.scheme ?? "https") + ":" + s }
            guard let u = URL(string: s, relativeTo: url)?.absoluteURL ?? URL(string: s.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? s, relativeTo: url)?.absoluteURL,
                  let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
            return u
        }

        func addImage(_ u: URL, source: ArticlePage.Image.Source, width: Int?, height: Int?, alt: String?, classes: String, context: Double, figure: Bool, bonus: Double = 0) {
            if isJunk(u, alt: alt, classes: classes) { return }
            if context < -1 { return }   // nav, footer, sidebars, off-site promos
            if let w = width, w > 0, w < 200 { return }
            if let h = height, h > 0, h < 150 { return }
            if let w = width, let h = height, w > 0, h > 0, Double(max(w, h)) / Double(min(w, h)) > 3.2 { return }   // banners, strips
            var score = context + (figure ? 1.0 : 0) + bonus
            if let w = width, let h = height, w > 0, h > 0 { score += min(1.5, log2(Double(w * h) / 160_000.0 + 1)) }
            if let alt, alt.count > 8 { score += 0.3 }
            score -= Double(position) * 0.01   // earlier in the article is more likely the lead image
            images.append(.init(url: u, source: source, width: width, height: height, alt: alt, score: score, position: position))
            position += 1
        }

        let scanner = TagScanner(html)
        while let item = scanner.next() {
            switch item {
            case .text(let t):
                if inTitle { titleText += t }
                if inScriptLD { scriptText += t }
            case .tag(let tag):
                let name = tag.name
                if name == "title" { inTitle = !tag.closing; if tag.closing, title == nil { title = decodeEntities(titleText).trimmingCharacters(in: .whitespacesAndNewlines) } ; continue }
                if name == "script" {
                    if !tag.closing, tag.attrs["type"]?.lowercased().contains("ld+json") == true { inScriptLD = true; scriptText = "" }
                    else if tag.closing, inScriptLD { inScriptLD = false; jsonLD.append(scriptText) }
                    continue
                }
                if name == "meta" {
                    let key = (tag.attrs["property"] ?? tag.attrs["name"] ?? tag.attrs["itemprop"])?.lowercased()
                    if let key, let content = tag.attrs["content"], metas[key] == nil { metas[key] = decodeEntities(content) }
                    continue
                }
                if name == "link", tag.attrs["rel"]?.lowercased() == "image_src", metas["link:image_src"] == nil {
                    metas["link:image_src"] = tag.attrs["href"]
                    continue
                }
                if containerTags.contains(name) && !tag.selfClosing {
                    if tag.closing {
                        if let i = stack.lastIndex(where: { $0.name == name }) {
                            if name == "picture", !pendingPicture.isEmpty { pendingPicture.removeAll() }
                            stack.removeSubrange(i...)
                        }
                    } else {
                        var w = 0.0
                        switch name {
                        case "main": w = 2
                        case "article":
                            // The first <article> is the story; later ones are usually teaser cards.
                            w = articlesSeen == 0 ? 2 : 0.3
                            articlesSeen += 1
                        case "figure": w = 1
                        case "header": w = stack.contains(where: { $0.name == "article" }) ? 0.5 : -1.5   // article header holds the hero
                        case "footer", "nav", "aside", "form": w = -3
                        default: break
                        }
                        if tag.attrs["role"]?.lowercased() == "main" { w += 2 }
                        if name == "a", let href = tag.attrs["href"], let target = absolute(href),
                           !["jpg", "jpeg", "png", "webp", "avif", "gif"].contains(target.pathExtension.lowercased()),
                           target.path != url.path || target.host != url.host {
                            // An image that links to another page is a teaser card (same site) or a promo/ad (off-site).
                            w -= isOffsite(target, from: url) ? 4 : 1.5
                        }
                        if matches(tag.attrs, furnitureWords) { w -= 2 }
                        else if matches(tag.attrs, contentWords) { w += 1 }
                        stack.append((name, w))
                    }
                    continue
                }
                if name == "source", !tag.closing, stack.contains(where: { $0.name == "picture" }) {
                    if let best = largest(srcset: tag.attrs["srcset"] ?? tag.attrs["data-srcset"]), let u = absolute(best.url) {
                        pendingPicture.append((u, best.width))
                    }
                    continue
                }
                if name == "video", !tag.closing, let poster = absolute(tag.attrs["poster"] ?? tag.attrs["data-poster"]) {
                    // A lede video's poster frame is the story's hero image.
                    let context = stack.reduce(0) { $0 + $1.weight }
                    addImage(poster, source: context > 0 ? .article : .page, width: nil, height: nil, alt: nil, classes: tag.attrs["class"] ?? "",
                             context: context, figure: stack.contains(where: { $0.name == "figure" }), bonus: 1.5)   // full-width lede
                    continue
                }
                if name == "img", !tag.closing {
                    let a = tag.attrs
                    let srcset = largest(srcset: a["data-srcset"] ?? a["data-lazy-srcset"] ?? a["srcset"])
                    var chosen: URL?
                    var w = Int(a["width"] ?? "") ?? Int(a["data-width"] ?? "")
                    let h = Int(a["height"] ?? "") ?? Int(a["data-height"] ?? "")
                    if let best = pendingPicture.max(by: { ($0.w ?? 0) < ($1.w ?? 0) }), (best.w ?? 0) > (srcset?.width ?? 0) {
                        chosen = best.url; if let bw = best.w { w = bw }
                    } else if let s = srcset, let u = absolute(s.url) {
                        chosen = u; if let sw = s.width { w = max(w ?? 0, sw) }
                    }
                    if chosen == nil {
                        for key in ["data-src", "data-lazy-src", "data-original", "data-full-src", "data-hi-res-src", "data-url", "src"] {
                            if let u = absolute(a[key]) { chosen = u; break }
                        }
                    }
                    pendingPicture.removeAll()
                    guard let u = chosen else { continue }
                    let context = stack.reduce(0) { $0 + $1.weight }
                    let classes = [a["class"], a["id"]].compactMap { $0 }.joined(separator: " ")
                    // Keep declared height proportional when srcset widened the width.
                    var hh = h
                    if let h, let ow = Int(a["width"] ?? ""), ow > 0, let w, w != ow { hh = h * w / ow }
                    addImage(u, source: context > 0 ? .article : .page, width: w, height: hh,
                             alt: a["alt"].map(decodeEntities), classes: classes, context: context,
                             figure: stack.contains(where: { $0.name == "figure" }))
                }
            }
        }

        // Meta images lead: they are the publisher's own pick for this article.
        var lead: [ArticlePage.Image] = []
        func meta(_ key: String, _ source: ArticlePage.Image.Source, _ bonus: Double) {
            guard let raw = metas[key], let u = absolute(raw) else { return }
            let lower = u.absoluteString.lowercased()
            if ["svg", "ico"].contains(u.pathExtension.lowercased()) || lower.hasPrefix("data:") { return }
            var score = 10 + bonus
            // A site-wide card (logo, default share image) goes behind the article's images.
            // ("social" in a share image's name is normal, so the general junk list doesn't apply.)
            let alt = metas[key + ":alt"]?.lowercased() ?? ""
            if defaultShareWords.contains(where: { lower.contains($0) }) || ["logo", "icon", "avatar", "placeholder"].contains(where: { alt.contains($0) || lower.contains($0) }) {
                score -= 9
            }
            let w = Int(metas[key + ":width"] ?? ""), h = Int(metas[key + ":height"] ?? "")
            lead.append(.init(url: u, source: source, width: w, height: h, alt: metas[key + ":alt"], score: score, position: -1))
        }
        meta("og:image:secure_url", .openGraph, 0.1)
        meta("og:image", .openGraph, 0)
        meta("og:image:url", .openGraph, 0)
        meta("twitter:image", .twitter, -0.5)
        meta("twitter:image:src", .twitter, -0.5)
        meta("link:image_src", .linkImage, -1)
        let demoted = Set(lead.filter { $0.score < 5 }.map { dedupeKey($0.url) })
        for (i, u) in jsonLDImages(jsonLD).compactMap(absolute).enumerated() where !isJunk(u, alt: nil, classes: "") {
            let score = demoted.contains(dedupeKey(u)) ? 0.5 : 8 - Double(i) * 0.1
            lead.append(.init(url: u, source: .jsonLD, width: nil, height: nil, alt: nil, score: score, position: -1))
        }

        // Article images that repeat a meta image boost it (it's both the share card and the hero).
        var all = lead + images.filter { $0.score > -1.5 }
        all.sort { $0.score > $1.score }
        var seen: [String: Int] = [:]
        var out: [ArticlePage.Image] = []
        for img in all {
            let key = dedupeKey(img.url)
            if let i = seen[key] {
                // A share card (og/twitter) is often a re-crop of the article's photo with the
                // publisher's branding on it; the article's own copy is what a reader sees (and what
                // an editor would screenshot). Keep the share card's rank, use the article copy, fall back to the card.
                let meta: Set<ArticlePage.Image.Source> = [.openGraph, .twitter, .linkImage, .jsonLD]
                if meta.contains(out[i].source), img.source == .article, out[i].fallback == nil, (img.width ?? 1000) >= 300 {
                    out[i].fallback = out[i].url
                    out[i].url = img.url
                    out[i].width = img.width; out[i].height = img.height
                    if out[i].alt == nil { out[i].alt = img.alt }
                }
                continue
            }
            seen[key] = out.count
            out.append(img)
        }
        func m(_ k: String) -> String? { metas[k].flatMap { $0.isEmpty ? nil : $0 } }
        return ArticlePage(url: url, title: m("og:title") ?? m("twitter:title") ?? title,
                           description: m("og:description") ?? m("twitter:description") ?? m("description"),
                           siteName: m("og:site_name"), images: out)
    }

    /// A larger copy of a CDN-sized image to try first: `width=465` / `w=465` query parameters raised
    /// to `target` (unsigned URLs only), or WordPress's `-1024x576` size suffix removed. `nil` if none.
    public static func upsized(_ url: URL, target: Int = 1400) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        if var items = parts.queryItems, !items.isEmpty {
            let signed = items.contains { ["sig", "signature", "token", "x-amz-signature", "hmac"].contains($0.name.lowercased())
                || ($0.name == "s" && ($0.value ?? "") != "none") }
            if !signed, let i = items.firstIndex(where: { ["width", "w"].contains($0.name.lowercased()) }),
               let w = Int(items[i].value ?? ""), w < target {
                items[i].value = String(target)
                items.removeAll { ["height", "h"].contains($0.name.lowercased()) }
                if let d = items.firstIndex(where: { $0.name == "dpr" }) { items[d].value = "1" }
                parts.queryItems = items
                return parts.url
            }
        }
        let name = url.deletingPathExtension().lastPathComponent
        if let r = name.range(of: #"-\d{2,4}x\d{2,4}$"#, options: .regularExpression) {
            let bare = String(name[..<r.lowerBound])
            var u = url.deletingLastPathComponent().appendingPathComponent(bare)
            if !url.pathExtension.isEmpty { u = u.appendingPathExtension(url.pathExtension) }
            var c = URLComponents(url: u, resolvingAgainstBaseURL: false)
            c?.query = parts.query
            return c?.url
        }
        return nil
    }

    /// Different registrable domain (compares the last two host labels; "co.uk"-style suffixes take three).
    static func isOffsite(_ target: URL, from page: URL) -> Bool {
        func site(_ u: URL) -> String {
            let labels = (u.host ?? "").lowercased().split(separator: ".")
            // Compound public suffixes (co.uk, com.au, ac.jp, …) take three labels, but "com" is only special
            // under the TLDs that actually define it.
            let compound: [Substring: Set<Substring>] = [
                "uk": ["co", "org", "ac", "gov", "me", "ltd", "plc", "net", "sch"], "au": ["com", "net", "org", "edu", "gov", "id"],
                "jp": ["co", "ac", "or", "ne", "go", "ad"], "nz": ["co", "org", "net", "ac", "govt", "school"],
                "br": ["com", "net", "org", "gov", "edu"], "in": ["co", "net", "org", "ac", "gov", "edu"],
                "za": ["co", "org", "ac", "gov", "net"], "kr": ["co", "or", "go", "ac", "ne"], "cn": ["com", "net", "org", "gov", "edu"],
                "hk": ["com", "org", "edu", "gov", "net"], "sg": ["com", "edu", "gov", "org", "net"], "tr": ["com", "org", "gov", "net", "edu"],
                "mx": ["com", "org", "gob", "net", "edu"], "ar": ["com", "org", "gob", "net", "edu"], "tw": ["com", "org", "gov", "edu", "net"],
            ]
            let n = labels.count >= 3 && (compound[labels[labels.count - 1]]?.contains(labels[labels.count - 2]) ?? false) ? 3 : 2
            return labels.suffix(n).joined(separator: ".")
        }
        return site(target) != site(page)
    }

    /// A hex digest/id (12+ hex digits with a digit), a UUID, or a long random mixed-case token (20+ letters/digits with
    /// upper case, lower case and a digit): names a CDN generates, as opposed to words an editor typed.
    static func isHashLike(_ name: String) -> Bool {
        if name.range(of: #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#, options: [.regularExpression, .caseInsensitive]) != nil { return true }
        if name.count >= 12, name.allSatisfy(\.isHexDigit), name.contains(where: \.isNumber) { return true }
        let alnum = name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        return name.count >= 20 && alnum && name.contains(where: \.isUppercase) && name.contains(where: \.isLowercase) && name.contains(where: \.isNumber)
    }

    /// Same picture at different sizes: WordPress `-1024x576`, query strings, `@2x`, CDN width paths.
    static func dedupeKey(_ url: URL) -> String {
        var raw = url.deletingPathExtension().lastPathComponent
        for pattern in [#"-\d{2,4}x\d{2,4}$"#, #"@\dx$"#, #"[-_](scaled|large|medium|small|thumb|thumbnail|full|original)$"#] {
            raw = raw.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        let name = raw.lowercased()
        // Only real content-hash / id names are unique without their path; anything word-like
        // ("featured-image", "quarterlyreport2026") repeats across posts and hosts.
        if isHashLike(raw) { return name }
        return (url.host ?? "") + url.deletingLastPathComponent().path + "/" + name
    }

    /// The largest candidate in a `srcset` ("a.jpg 800w, b.jpg 1600w" or "a.jpg 1x, b.jpg 2x").
    static func largest(srcset: String?) -> (url: String, width: Int?)? {
        guard let srcset, !srcset.isEmpty else { return nil }
        var best: (url: String, width: Int?, rank: Double)?
        // HTML srcset parsing: a URL runs to the next whitespace (commas inside it are kept, e.g. Cloudinary);
        // trailing commas end a descriptor-less candidate; otherwise the descriptor runs to the next comma.
        var parts: [String] = []
        let chars = Array(srcset)
        var i = 0
        while i < chars.count {
            while i < chars.count, chars[i].isWhitespace || chars[i] == "," { i += 1 }
            var url = ""
            while i < chars.count, !chars[i].isWhitespace { url.append(chars[i]); i += 1 }
            guard !url.isEmpty else { continue }
            var descriptor = ""
            if url.hasSuffix(",") {
                while url.hasSuffix(",") { url.removeLast() }
            } else {
                while i < chars.count, chars[i] != "," { descriptor.append(chars[i]); i += 1 }
            }
            parts.append(descriptor.isEmpty ? url : url + " " + descriptor.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        for part in parts {
            let fields = part.split(separator: " ", omittingEmptySubsequences: true)
            guard let first = fields.first else { continue }
            var width: Int?
            var rank = 1.0
            if fields.count > 1 {
                let d = fields[1].lowercased()
                if d.hasSuffix("w"), let w = Int(d.dropLast()) { width = w; rank = Double(w) }
                else if d.hasSuffix("x"), let x = Double(d.dropLast()) { rank = x }
            }
            if best == nil || rank > best!.rank { best = (String(first), width, rank) }
        }
        return best.map { ($0.url, $0.width) }
    }

    /// `"image"` values from JSON-LD (string, array, or ImageObject with url).
    static func jsonLDImages(_ scripts: [String]) -> [String] {
        var out: [String] = []
        func visit(_ v: Any, depth: Int) {
            guard depth < 6, out.count < 4 else { return }
            if let d = v as? [String: Any] {
                if let img = d["image"] { collect(img) }
                if let g = d["@graph"] { visit(g, depth: depth + 1) }
            } else if let a = v as? [Any] {
                for x in a { visit(x, depth: depth + 1) }
            }
        }
        func collect(_ v: Any) {
            if let s = v as? String { out.append(s) }
            else if let d = v as? [String: Any], let s = (d["url"] ?? d["contentUrl"]) as? String { out.append(s) }
            else if let a = v as? [Any] { a.prefix(3).forEach(collect) }
        }
        for s in scripts {
            if let data = decodeEntities(s).data(using: .utf8), let v = try? JSONSerialization.jsonObject(with: data) { visit(v, depth: 0) }
        }
        return out
    }

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var r = s
        for (k, v) in [("&quot;", "\""), ("&#39;", "'"), ("&#039;", "'"), ("&apos;", "'"), ("&lt;", "<"),
                       ("&gt;", ">"), ("&nbsp;", " "), ("&#x27;", "'"), ("&#8217;", "\u{2019}"), ("&rsquo;", "\u{2019}"),
                       ("&#8216;", "\u{2018}"), ("&lsquo;", "\u{2018}"), ("&#8220;", "\u{201C}"), ("&#8221;", "\u{201D}"),
                       ("&ldquo;", "\u{201C}"), ("&rdquo;", "\u{201D}"), ("&#8211;", "\u{2013}"), ("&ndash;", "\u{2013}"),
                       ("&#8212;", "\u{2014}"), ("&mdash;", "\u{2014}"), ("&#x2F;", "/"), ("&#47;", "/")] {
            r = r.replacingOccurrences(of: k, with: v)
        }
        // `&amp;` last, so `&amp;quot;` decodes once (to `&quot;`) instead of twice.
        return r.replacingOccurrences(of: "&amp;", with: "&")
    }
}

/// Minimal HTML tokenizer: tags (with attributes) and text. Skips comments, and the bodies of
/// `<style>` and non-JSON-LD `<script>` elements.
final class TagScanner {
    enum Item { case tag(ArticleImageExtractor.Tag), text(String) }
    private let s: [UInt8]
    private var i = 0
    private var rawUntil: String?   // inside <script>/<style>: skip to this closing tag
    private var keepRaw = false

    init(_ html: String) { s = Array(html.utf8) }

    func next() -> Item? {
        if let end = rawUntil {
            let start = i
            let needle = Array(end.utf8)
            while i < s.count {
                if s[i] == UInt8(ascii: "<"), matchCI(needle, at: i) { break }
                i += 1
            }
            rawUntil = nil
            if keepRaw, i > start { keepRaw = false; return .text(String(decoding: s[start..<i], as: UTF8.self)) }
            keepRaw = false
        }
        guard i < s.count else { return nil }
        if s[i] != UInt8(ascii: "<") {
            let start = i
            while i < s.count, s[i] != UInt8(ascii: "<") { i += 1 }
            return .text(String(decoding: s[start..<i], as: UTF8.self))
        }
        // comment
        if matchCI(Array("<!--".utf8), at: i) {
            i += 4
            while i + 2 < s.count, !(s[i] == UInt8(ascii: "-") && s[i + 1] == UInt8(ascii: "-") && s[i + 2] == UInt8(ascii: ">")) { i += 1 }
            i = min(s.count, i + 3)
            return next()
        }
        i += 1
        var closing = false
        if i < s.count, s[i] == UInt8(ascii: "/") { closing = true; i += 1 }
        let nameStart = i
        while i < s.count, isNameByte(s[i]) { i += 1 }
        let name = String(decoding: s[nameStart..<i], as: UTF8.self).lowercased()
        if name.isEmpty {   // "<!DOCTYPE", "< " etc.
            while i < s.count, s[i] != UInt8(ascii: ">") { i += 1 }
            i += 1
            return next()
        }
        var attrs: [String: String] = [:]
        var selfClosing = false
        while i < s.count {
            while i < s.count, isSpace(s[i]) { i += 1 }
            guard i < s.count else { break }
            if s[i] == UInt8(ascii: ">") { i += 1; break }
            if s[i] == UInt8(ascii: "/") { selfClosing = true; i += 1; continue }
            let ks = i
            while i < s.count, !isSpace(s[i]), s[i] != UInt8(ascii: "="), s[i] != UInt8(ascii: ">"), s[i] != UInt8(ascii: "/") || i == ks { i += 1 }
            let key = String(decoding: s[ks..<i], as: UTF8.self).lowercased()
            while i < s.count, isSpace(s[i]) { i += 1 }
            var value = ""
            if i < s.count, s[i] == UInt8(ascii: "=") {
                i += 1
                while i < s.count, isSpace(s[i]) { i += 1 }
                if i < s.count, s[i] == UInt8(ascii: "\"") || s[i] == UInt8(ascii: "'") {
                    let q = s[i]; i += 1
                    let vs = i
                    while i < s.count, s[i] != q { i += 1 }
                    value = String(decoding: s[vs..<min(i, s.count)], as: UTF8.self)
                    i += 1
                } else {
                    let vs = i
                    while i < s.count, !isSpace(s[i]), s[i] != UInt8(ascii: ">") { i += 1 }
                    value = String(decoding: s[vs..<i], as: UTF8.self)
                }
            }
            if !key.isEmpty, attrs[key] == nil { attrs[key] = value }
        }
        if !closing, name == "script" || name == "style" {
            rawUntil = "</" + name
            keepRaw = name == "script" && (attrs["type"]?.lowercased().contains("ld+json") ?? false)
        }
        if ["img", "meta", "link", "source", "br", "hr", "input"].contains(name) { selfClosing = true }
        return .tag(.init(name: name, attrs: attrs, closing: closing, selfClosing: selfClosing))
    }

    private func isNameByte(_ b: UInt8) -> Bool {
        (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39) || b == UInt8(ascii: "-") || b == UInt8(ascii: ":")
    }
    private func isSpace(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C }
    private func matchCI(_ needle: [UInt8], at j: Int) -> Bool {
        guard j + needle.count <= s.count else { return false }
        for k in 0..<needle.count {
            var a = s[j + k]; if a >= 0x41 && a <= 0x5A { a += 32 }
            var b = needle[k]; if b >= 0x41 && b <= 0x5A { b += 32 }
            if a != b { return false }
        }
        return true
    }
}
