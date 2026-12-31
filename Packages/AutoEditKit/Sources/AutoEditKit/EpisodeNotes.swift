import CryptoKit
import Foundation

/// The show's notes document for an episode (the chosen topics with article links),
/// attached to an edit. Parsed once from the file the user chose; the file itself is
/// never changed. Saved with the edit (`ReviewLog.notes`).
public struct EpisodeNotes: Codable, Sendable, Equatable {
    public struct Link: Codable, Sendable, Equatable, Hashable {
        public var url: String
        /// Link text (or the URL's host when the link was a bare URL).
        public var text: String
        /// A label in front of the link ("Chapter link", "Source"), if any.
        public var label: String?
        public init(url: String, text: String, label: String? = nil) { self.url = url; self.text = text; self.label = label }
    }

    public struct Topic: Codable, Sendable, Equatable, Identifiable {
        public var id: UUID
        public var heading: String
        /// The section's text without the heading (links' text included), shortened.
        public var body: String
        /// In document order, except that a link designated as the chapter link comes first.
        public var links: [Link]
        /// The part of the show it's in, from a marker line ("Intro", "Jon", "Eric Fun"), if any.
        public var segment: String?
        /// The full section text when `body` was shortened (for matching).
        public var detail: String?
        public init(id: UUID = UUID(), heading: String, body: String = "", links: [Link] = []) {
            self.id = id; self.heading = heading; self.body = body; self.links = links
        }
        /// Heading, body and link texts: what the topic is about (for matching).
        public var text: String { ([heading, detail ?? body] + links.map(\.text)).joined(separator: " ") }
    }

    public enum Format: String, Codable, Sendable { case markdown, text, docx, html, rtf, doc }

    public var format = "autoedit-episode-notes"
    public var formatVersion = 1
    public var fileName: String
    /// SHA-256 of the file's bytes when it was attached.
    public var sha256: String
    public var sourceFormat: Format
    public var attached: Date
    public var topics: [Topic]
    /// Fetched page titles (`og:title` or `<title>`, cleaned: no dates or site name) by link URL; a cache.
    public var articleTitles: [String: String]?
    /// Fetched page descriptions (`og:description` or `<meta name="description">`) by link URL.
    public var articleDescriptions: [String: String]?
    /// Short chapter titles made from the page titles (2–4 words) by link URL.
    public var articleShortTitles: [String: String]?
    /// Short chapter titles made from the topic headings (no dates; 2–4 words) by heading text.
    public var headingShortTitles: [String: String]?

    public init(fileName: String, sha256: String, sourceFormat: Format, attached: Date = Date(), topics: [Topic],
                articleTitles: [String: String]? = nil) {
        self.fileName = fileName; self.sha256 = sha256; self.sourceFormat = sourceFormat; self.attached = attached
        self.topics = topics; self.articleTitles = articleTitles
    }

    public func topic(_ id: UUID?) -> Topic? { id.flatMap { id in topics.first { $0.id == id } } }

    /// The fetched page title of a topic's first link.
    public func articleTitle(for topic: Topic) -> String? {
        topic.links.first.flatMap { articleTitles?[$0.url] }
    }

    /// File extensions a notes document can have.
    public static let fileExtensions: Set<String> = ["md", "markdown", "txt", "text", "docx", "html", "htm", "rtf", "doc", "gdoc"]

    public static func format(forExtension ext: String) -> Format? {
        switch ext.lowercased() {
        case "md", "markdown": .markdown
        case "txt", "text": .text
        case "docx": .docx
        case "html", "htm": .html
        case "rtf": .rtf
        case "doc": .doc
        default: nil
        }
    }

    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Markdown or plain text notes (the rich formats go through `EpisodeNotes.load`, which uses AppKit or UIKit).
    public static func parse(markdown: String, fileName: String = "notes.md", sha256: String = "",
                             sourceFormat: Format = .markdown) -> EpisodeNotes {
        EpisodeNotes(fileName: fileName, sha256: sha256, sourceFormat: sourceFormat,
                     topics: NotesOutline.topics(from: NotesMarkdown.blocks(from: markdown)))
    }
}

// MARK: - Document blocks

/// One paragraph of a notes document, whatever its format.
public struct NotesBlock: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case heading(Int)                 // 1...6
        case paragraph
        case listItem(ordered: Bool, depth: Int)
    }
    public var kind: Kind
    /// Plain text with link text in place (markup removed).
    public var text: String
    public var links: [EpisodeNotes.Link]
    /// The whole paragraph is bold (a heading in documents that don't use heading styles).
    public var bold: Bool
    /// A blank line came before it (plain text and Markdown).
    public var afterBlank: Bool
    public init(kind: Kind, text: String, links: [EpisodeNotes.Link] = [], bold: Bool = false, afterBlank: Bool = false) {
        self.kind = kind; self.text = text; self.links = links; self.bold = bold; self.afterBlank = afterBlank
    }
}

/// Turns blocks into topics, keeping document order.
///
/// 1. Segment markers: short lines naming a part of the show ("Intro", "Followup", a
///    host's name, "Eric Fun") split the document into segments (when there are two or more).
/// 2. Topic headings: the heading level (or bold lines, numbered items, short lines
///    above links) with the most sections that have links. A level whose headings mostly
///    repeat ("Fact Spine", "Producer Notes" under every story) is a template, not topics.
/// 3. In a segment with topic headings, each heading is a topic; links between the marker
///    and the first heading are that topic's first links (the host put them there), after a
///    designated chapter link. A segment without topic headings is one topic (its first bold
///    or short line names it).
public enum NotesOutline {
    /// Candidate "levels" a topic can start at: heading levels 1–6, then 7 = bold line,
    /// 8 = numbered item, 9 = a short line directly above a linked paragraph.
    static func level(of b: NotesBlock, next: NotesBlock?) -> Int? {
        switch b.kind {
        case .heading(let l): return min(max(l, 1), 6)
        case .listItem(let ordered, let depth):
            if b.bold && b.links.isEmpty && b.text.count <= 160 { return 7 }
            return ordered && depth == 0 && !b.links.isEmpty ? 8 : nil
        case .paragraph:
            if b.bold && b.links.isEmpty && b.text.count <= 160 { return 7 }
            if b.links.isEmpty, b.text.count <= 120, !b.text.hasSuffix("."), let next, !next.links.isEmpty,
               next.kind == .paragraph || { if case .listItem = next.kind { return true } else { return false } }() { return 9 }
            return nil
        }
    }

    /// Words a segment marker is made of (show parts and the hosts' names).
    static let markerWords: Set<String> = ["intro", "introduction", "followup", "followups", "follow", "up", "follow-up",
        "follow-ups", "eric", "jon", "fun", "efun", "jfun", "outro", "news", "sponsor", "sponsors", "ad", "ads", "housekeeping",
        "feedback", "mailbag", "listener", "questions", "picks", "pick", "closing", "wrap", "segment", "main", "topic", "topics",
        "security", "consumer", "bridge", "lightning", "round", "extra", "extras", "bonus", "&", "and", "+"]

    static func isMarker(_ b: NotesBlock) -> Bool {
        guard b.links.isEmpty, b.text.count <= 24 else { return false }
        switch b.kind { case .paragraph, .heading: break; default: return false }
        let words = b.text.lowercased().split(whereSeparator: { $0 == " " || $0 == "/" })
        return !words.isEmpty && words.count <= 3 && words.allSatisfy { markerWords.contains(String($0).trimmingCharacters(in: .punctuationCharacters)) || markerWords.contains(String($0)) }
    }

    struct Section { var head: NotesBlock; var body: [NotesBlock]; var preamble: [NotesBlock] = []; var segment: String? }

    /// Sections at `level` (a shallower heading or a marker closes one).
    static func sections(_ blocks: [NotesBlock], levels: [Int?], markers: Set<Int>, at level: Int) -> [Section] {
        var out: [Section] = []
        var open = false
        for (i, b) in blocks.enumerated() {
            if markers.contains(i) { open = false; continue }
            if let l = levels[i], l == level {
                out.append(Section(head: b, body: [])); open = true
            } else if let l = levels[i], l < level, l <= 6 {
                open = false
            } else if open {
                out[out.count - 1].body.append(b)
            }
        }
        return out.filter { !$0.head.text.isEmpty || !$0.head.links.isEmpty }
    }

    static func linked(_ s: Section) -> Bool { !s.head.links.isEmpty || s.body.contains { !$0.links.isEmpty } }

    /// Mostly repeated heading texts: a per-story template.
    static func isTemplate(_ heads: [NotesBlock]) -> Bool {
        guard heads.count >= 4 else { return false }
        let keys = heads.map { cleanHeading($0.text).lowercased() }
        let repeated = keys.filter { k in keys.filter { $0 == k }.count > 1 }.count
        return Double(repeated) / Double(keys.count) >= 0.4
    }

    static func chooseLevel(_ blocks: [NotesBlock], levels: [Int?], markers: Set<Int>) -> Int? {
        let present = Set(levels.compactMap { $0 }).sorted().filter { l in
            !isTemplate(blocks.indices.filter { levels[$0] == l }.map { blocks[$0] })
        }
        var counts: [Int: Int] = [:]
        for l in present { counts[l] = sections(blocks, levels: levels, markers: markers, at: l).filter(linked).count }
        // headings first (most linked sections; ties go to the shallower level), then bold
        // lines, numbered items and short lines; at least two linked sections to win
        let need = markers.isEmpty ? 2 : 1
        let headingBest = present.filter { $0 <= 6 }.max { (counts[$0]!, -$0) < (counts[$1]!, -$1) }
        if let h = headingBest, counts[h]! >= need { return h }
        for l in [7, 8, 9] where (counts[l] ?? 0) >= 2 { return l }
        if !markers.isEmpty { return nil }      // the segments are the topics
        if let best = present.max(by: { (counts[$0]!, -$0) < (counts[$1]!, -$1) }), counts[best]! >= 1 { return best }
        // no links anywhere: topics are the most frequent heading level
        return present.filter { $0 <= 6 }.max { sections(blocks, levels: levels, markers: markers, at: $0).count < sections(blocks, levels: levels, markers: markers, at: $1).count }
    }

    public static func topics(from input: [NotesBlock]) -> [EpisodeNotes.Topic] {
        // pasted HTML source ("<li>…</li>") and empty lines are not notes
        let blocks = joiningWrappedHeadings(input.filter {
            (!$0.text.trimmingCharacters(in: .whitespaces).isEmpty || !$0.links.isEmpty)
                && $0.text.range(of: #"^</?[a-zA-Z][^>]*>"#, options: .regularExpression) == nil
        })
        guard !blocks.isEmpty else { return [] }
        let markerIdx = blocks.indices.filter { isMarker(blocks[$0]) }
        let markers: Set<Int> = markerIdx.count >= 2 ? Set(markerIdx) : []
        let levels = blocks.indices.map { i -> Int? in
            markers.contains(i) ? nil : level(of: blocks[i], next: i + 1 < blocks.count ? blocks[i + 1] : nil)
        }
        let chosen = chooseLevel(blocks, levels: levels, markers: markers)
        if markers.isEmpty {
            guard let level = chosen else {
                // no structure: every paragraph with a link is a topic
                return blocks.filter { !$0.links.isEmpty }.map { b in
                    let text = cleanHeading(withoutURLs(b.text))
                    return EpisodeNotes.Topic(heading: text.isEmpty ? b.links[0].text : text, links: ordered(b.links, blocks: [b]))
                }
            }
            return sections(blocks, levels: levels, markers: [], at: level).compactMap { topic($0, level: level) }
        }
        // segments
        var out: [EpisodeNotes.Topic] = []
        let bounds = markerIdx + [blocks.count]
        for (k, start) in markerIdx.enumerated() {
            let range = (start + 1)..<bounds[k + 1]
            guard !range.isEmpty else { continue }
            let seg = Array(blocks[range]), segLevels = Array(levels[range])
            let name = blocks[start].text
            let heads = chosen.map { l in segLevels.indices.filter { segLevels[$0] == l } } ?? []
            if let level = chosen, let first = heads.first {
                var secs = sections(seg, levels: segLevels, markers: [], at: level)
                if !secs.isEmpty { secs[0].preamble = Array(seg[..<first]) }
                out += secs.compactMap { s in var s = s; s.segment = name; return topic(s, level: level) }
            } else {
                let named = seg.first { $0.bold && $0.links.isEmpty && !$0.text.hasSuffix(":") }
                    ?? seg.first { $0.links.isEmpty && $0.text.count <= 120 && !$0.text.hasSuffix(":") }
                let head = named ?? NotesBlock(kind: .paragraph, text: name)
                let rest = seg.filter { $0 != head }
                var s = Section(head: head, body: rest, segment: name)
                if named == nil { s.head.text = name }
                if !linked(s) && rest.isEmpty && named == nil { continue }
                if let t = topic(s, level: 0) { out.append(t) }
            }
        }
        return out
    }

    /// A heading typed over two lines is two heading blocks in a row: they become one.
    static func joiningWrappedHeadings(_ blocks: [NotesBlock]) -> [NotesBlock] {
        var out: [NotesBlock] = []
        for b in blocks {
            if let a = out.last, continuesHeading(b, after: a) {
                out[out.count - 1].text = a.text + " " + b.text
                out[out.count - 1].links = b.links
            } else {
                out.append(b)
            }
        }
        return out
    }

    /// Words a heading's first line can stop at but a whole heading doesn't end with.
    static let joiningWords: Set<String> = ["a", "an", "the", "and", "or", "&"]

    /// Whether `b` is the second line of heading `a`: the same kind of heading, going on in
    /// lower case or after a comma or joining word. Other neighbouring headings are two topics.
    static func continuesHeading(_ b: NotesBlock, after a: NotesBlock) -> Bool {
        guard a.kind == b.kind, a.links.isEmpty, !b.afterBlank, !isMarker(a), !isMarker(b), let end = a.text.last,
              !".:?!".contains(end), a.text.count + b.text.count < 160 else { return false }
        // a line with a number of its own ("#2 Title", "[2] Title", "Topic 2: Title") is a new heading; "5G" is a word
        guard b.text.range(of: #"^(?:(?:No\.?|Topic|Story|Segment|Item)\s*)?[#(\[]?\s*\d+(?![\p{L}\d])"#,
                           options: [.regularExpression, .caseInsensitive]) == nil else { return false }
        switch a.kind {
        case .heading: break
        case .paragraph: guard a.bold, b.bold, b.links.isEmpty else { return false }
        case .listItem: return false
        }
        func startsLower(_ s: String) -> Bool {
            let word = s.prefix { $0 != " " }
            return word.first?.isLowercase == true && word == word.lowercased()
        }
        if startsLower(b.text), !startsLower(cleanHeading(a.text)) { return true }
        let last = String(a.text.split(separator: " ").last ?? "")
        return end == "," || (last != "A" && joiningWords.contains(last.lowercased()))     // "Plan A" is a name
    }

    static func topic(_ s: Section, level: Int) -> EpisodeNotes.Topic? {
        var heading = cleanHeading(withoutURLs(s.head.text))
        if heading.isEmpty { heading = s.head.links.first?.text ?? "" }
        guard !heading.isEmpty else { return nil }
        let all = s.preamble + [s.head] + s.body
        let texts = (s.preamble + s.body).map { withoutURLs($0.text) }.filter { !$0.isEmpty }
        let links = ordered(all.flatMap(\.links), blocks: all, first: s.preamble.flatMap(\.links))
        let body = texts.joined(separator: " ")
        if links.isEmpty && body.isEmpty && level > 6 { return nil }
        var t = EpisodeNotes.Topic(heading: heading, body: shorten(body, 600), links: links)
        t.segment = s.segment
        if body.count > 600 { t.detail = shorten(body, 12_000) }
        return t
    }

    static func isChapterLink(_ link: EpisodeNotes.Link) -> Bool {
        (link.label ?? "").lowercased().contains("chapter")
            || link.text.range(of: #"^chapter(?:[\s-]+(?:link|url))?[:\s]*$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Links deduplicated: the one designated as the chapter link first, then `first`
    /// (put above the topic by the host), then the rest in document order.
    static func ordered(_ links: [EpisodeNotes.Link], blocks: [NotesBlock], first: [EpisodeNotes.Link] = []) -> [EpisodeNotes.Link] {
        var out: [EpisodeNotes.Link] = []
        for l in links {
            if let i = out.firstIndex(where: { $0.url == l.url }) {
                if out[i].label == nil || (l.label ?? "").lowercased().contains("chapter") { out[i].label = l.label ?? out[i].label }
                if !isChapterLink(out[i]), isChapterLink(l) { out[i].text = l.text }
            } else {
                out.append(l)
            }
        }
        let pre = Set(first.map(\.url))
        out = out.filter { pre.contains($0.url) } + out.filter { !pre.contains($0.url) }
        if let i = out.firstIndex(where: { isChapterLink($0) }), i > 0 {
            out.insert(out.remove(at: i), at: 0)
        }
        return out
    }

    /// "1. Topic", "#2 – Topic", "Topic 3: Title" -> the title; markup and trailing colons dropped.
    public static func cleanHeading(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        for pattern in [#"^(?:#|No\.?\s*)?\d{1,2}\s*[\.\):–—-]\s*"#, #"^(?:Topic|Story|Segment|Item)\s*\d{1,2}\s*[:\.–—-]\s*"#] {
            if let r = t.range(of: pattern, options: [.regularExpression, .caseInsensitive]) { t.removeSubrange(r) }
        }
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: "*_` \t"))
        if let r = t.range(of: #"^(?:podcast\s+|segment\s+)?(?:brief|notes|topic|story|segment)\s*:\s*"#, options: [.regularExpression, .caseInsensitive]),
           t[r.upperBound...].count >= 8 { t.removeSubrange(r) }
        while let last = t.last, ":-–—|".contains(last) || last == " " { t.removeLast() }
        return t.trimmingCharacters(in: .whitespaces)
    }

    static func withoutURLs(_ s: String) -> String {
        let t = s.replacingOccurrences(of: #"(?:https?://|www\.)\S+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        // "Source:" left on its own once the URL is gone
        guard t != s.trimmingCharacters(in: .whitespaces) else { return t }
        return t.range(of: #"^[^:]{1,30}:\s*$"#, options: .regularExpression) != nil ? "" : t
    }

    static func shorten(_ s: String, _ n: Int) -> String {
        guard s.count > n else { return s }
        let cut = s.prefix(n)
        return (cut.range(of: " ", options: .backwards).map { String(cut[..<$0.lowerBound]) } ?? String(cut)) + "…"
    }
}

// MARK: - Links

public enum NotesLinks {
    /// A usable web link: http(s), Google's redirect unwrapped, `www.` given a scheme.
    public static func normalized(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("<") && s.hasSuffix(">") { s = String(s.dropFirst().dropLast()) }
        if s.lowercased().hasPrefix("www.") { s = "https://" + s }
        guard var c = URLComponents(string: s), let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = c.host, !host.isEmpty else { return nil }
        // Google Docs exports wrap links: https://www.google.com/url?q=<real>&sa=D...
        if host.hasSuffix("google.com"), c.path == "/url",
           let q = c.queryItems?.first(where: { $0.name == "q" || $0.name == "url" })?.value, q != s {
            return normalized(q)
        }
        c.scheme = scheme
        return c.string ?? s
    }

    /// Bare URLs in text (trailing punctuation and unbalanced brackets dropped).
    public static func bare(in text: String) -> [(range: Range<String.Index>, url: String)] {
        guard let re = try? NSRegularExpression(pattern: #"(?:https?://|www\.)[^\s<>"'\]\[]+"#, options: [.caseInsensitive]) else { return [] }
        var out: [(Range<String.Index>, String)] = []
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let r = Range(m.range, in: text) else { continue }
            var s = String(text[r])
            while let last = s.last, ".,;:!?*_".contains(last) || (last == ")" && s.filter({ $0 == "(" }).count < s.filter({ $0 == ")" }).count) {
                s.removeLast()
            }
            let end = text.index(r.lowerBound, offsetBy: s.count)
            if let url = normalized(s) { out.append((r.lowerBound..<end, url)) }
        }
        return out
    }

    static func host(_ url: String) -> String {
        let h = URLComponents(string: url)?.host ?? url
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }

    /// "Chapter link: https://…" -> "Chapter link" (the text just before a link, if it reads as a label).
    static func label(before prefix: Substring) -> String? {
        let p = prefix.trimmingCharacters(in: .whitespaces)
        guard p.hasSuffix(":") || p.hasSuffix("–") || p.hasSuffix("-") else { return nil }
        let words = p.dropLast().trimmingCharacters(in: .whitespaces)
        let lastClause = words.split(whereSeparator: { ".;|".contains($0) }).last.map(String.init) ?? words
        let label = lastClause.trimmingCharacters(in: CharacterSet(charactersIn: "*_-• \t"))
        return label.isEmpty || label.count > 40 ? nil : label
    }
}

// MARK: - Markdown and plain text

public enum NotesMarkdown {
    public static func blocks(from text: String) -> [NotesBlock] {
        var out: [NotesBlock] = []
        var blank = false
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let raw = lines[i]
            let line = raw.trimmingCharacters(in: .whitespaces)
            i += 1
            if line.isEmpty { blank = true; continue }
            // setext headings ("Title" over "===" / "---")
            if i < lines.count, !line.hasPrefix("#"), !line.hasPrefix("-"), !line.hasPrefix("*"),
               lines[i].trimmingCharacters(in: .whitespaces).range(of: #"^(=+|-{3,})$"#, options: .regularExpression) != nil {
                let level = lines[i].contains("=") ? 1 : 2
                lines[i] = ""
                out.append(block(.heading(level), line, afterBlank: blank)); blank = false
                continue
            }
            if line.range(of: #"^([-*_]\s*){3,}$"#, options: .regularExpression) != nil { blank = true; continue }   // rule
            if let m = line.range(of: #"^#{1,6}(\s+|$)"#, options: .regularExpression) {
                let level = line[m].filter { $0 == "#" }.count
                var t = String(line[m.upperBound...])
                t = t.replacingOccurrences(of: #"\s+#+\s*$"#, with: "", options: .regularExpression)
                out.append(block(.heading(level), t, afterBlank: blank)); blank = false
                continue
            }
            let indent = raw.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            if let m = line.range(of: #"^(\d{1,3}[\.\)]|[-*+•])\s+"#, options: .regularExpression) {
                let ordered = line[m].first?.isNumber ?? false
                out.append(block(.listItem(ordered: ordered, depth: indent / 2), String(line[m.upperBound...]), afterBlank: blank))
                blank = false
                continue
            }
            var t = line
            if t.hasPrefix(">") { t = String(t.drop { $0 == ">" || $0 == " " }) }
            out.append(block(.paragraph, t, afterBlank: blank)); blank = false
        }
        return out
    }

    static func isBold(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        for m in ["**", "__"] where t.hasPrefix(m) {
            var inner = t.dropFirst(2)
            if inner.hasSuffix(":") { inner = inner.dropLast() }
            if inner.hasSuffix(m), inner.count > 2, !inner.dropLast(2).contains(m) { return true }
        }
        return false
    }

    /// Inline markup -> text and links: `[text](url)`, `<url>`, bare URLs, emphasis, escapes.
    static func block(_ kind: NotesBlock.Kind, _ source: String, afterBlank: Bool) -> NotesBlock {
        let bold = isBold(source)
        var text = ""
        var links: [EpisodeNotes.Link] = []
        var s = Substring(source)
        while !s.isEmpty {
            if s.hasPrefix("\\"), s.count > 1 {                      // \- \. \* (Google Docs escapes)
                s = s.dropFirst(); text.append(s.removeFirst()); continue
            }
            if s.hasPrefix("!["), let close = s.range(of: "]("), let end = s[close.upperBound...].firstIndex(of: ")") {
                s = s[s.index(after: end)...]; continue                 // images
            }
            if s.hasPrefix("["), let (label, url, rest) = mdLink(s) {
                let clean = plain(label)
                if let u = NotesLinks.normalized(url) {
                    links.append(.init(url: u, text: clean.isEmpty ? NotesLinks.host(u) : clean, label: NotesLinks.label(before: Substring(text))))
                }
                text += clean
                s = rest
                continue
            }
            if s.hasPrefix("<"), let end = s.firstIndex(of: ">"), let u = NotesLinks.normalized(String(s[s.index(after: s.startIndex)..<end])) {
                links.append(.init(url: u, text: NotesLinks.host(u), label: NotesLinks.label(before: Substring(text))))
                text += u
                s = s[s.index(after: end)...]
                continue
            }
            if s.hasPrefix("**") || s.hasPrefix("__") { s = s.dropFirst(2); continue }
            if (s.hasPrefix("*") || s.hasPrefix("_") || s.hasPrefix("`")), text.last.map({ !$0.isLetter && !$0.isNumber }) ?? true {
                s = s.dropFirst(); continue
            }
            if (s.hasPrefix("*") || s.hasPrefix("`")) { s = s.dropFirst(); continue }
            text.append(s.removeFirst())
        }
        // bare URLs left in the text
        let known = Set(links.map(\.url))
        for (r, u) in NotesLinks.bare(in: text) where !known.contains(u) {
            links.append(.init(url: u, text: NotesLinks.host(u), label: NotesLinks.label(before: text[..<r.lowerBound])))
        }
        let t = text.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        return NotesBlock(kind: kind, text: t, links: links, bold: bold, afterBlank: afterBlank)
    }

    /// `[label](url "title")` at the start of `s`: label, url, rest (nested brackets in the label allowed).
    static func mdLink(_ s: Substring) -> (String, String, Substring)? {
        var depth = 0
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "[" { depth += 1 } else if s[i] == "]" { depth -= 1; if depth == 0 { break } }
            i = s.index(after: i)
        }
        guard i < s.endIndex else { return nil }
        let label = String(s[s.index(after: s.startIndex)..<i])
        let after = s.index(after: i)
        guard after < s.endIndex, s[after] == "(" else { return nil }
        var j = s.index(after: after), parens = 1
        while j < s.endIndex {
            if s[j] == "(" { parens += 1 } else if s[j] == ")" { parens -= 1; if parens == 0 { break } }
            j = s.index(after: j)
        }
        guard j < s.endIndex else { return nil }
        var url = String(s[s.index(after: after)..<j]).trimmingCharacters(in: .whitespaces)
        if let sp = url.firstIndex(of: " ") { url = String(url[..<sp]) }      // drop a "title"
        return (label, url, s[s.index(after: j)...])
    }

    static func plain(_ s: String) -> String {
        s.replacingOccurrences(of: #"[*_`]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\", with: "").trimmingCharacters(in: .whitespaces)
    }
}
