import AutoEditKit
import AutoEditTitles
import Foundation

// Chapter title options, shared by CastSnip's multitrack editor and its main (metadata)
// window: episode-title-style phrases said in the chapter, then short article and
// topic titles. UI-free; the same inputs give the same options in both windows.

/// A one-click chapter title.
public struct ChapterTitleOption: Codable, Sendable, Equatable, Identifiable {
    /// `articleFull` is retained for decoding choices recorded before short-only article options.
    public enum Source: String, Codable, Sendable { case topic, article, articleFull = "article-full", spoken, generated }
    public var source: Source
    public var text: String
    /// e.g. "said at 12:34" or the article's host.
    public var detail: String?
    /// For a short article or heading title: the full title (shown in the tooltip).
    public var full: String?
    public var id: String { source.rawValue + ":" + text }

    public init(source: Source, text: String, detail: String? = nil, full: String? = nil) {
        self.source = source; self.text = text; self.detail = detail; self.full = full
    }
}

/// Fetched page titles and descriptions by link URL, and the short titles made from them
/// and from topic headings: a cache that sits in `EpisodeNotes` in the multitrack editor,
/// and per audio file in the main window (where chapters can have links without notes).
public struct ChapterTitleArticles: Codable, Sendable, Equatable {
    public var titles: [String: String] = [:]
    public var descriptions: [String: String] = [:]
    public var shortTitles: [String: String] = [:]
    /// By topic heading text.
    public var headingShortTitles: [String: String] = [:]

    public init() {}

    /// The cache stored in the notes.
    public init(notes: EpisodeNotes) {
        titles = notes.articleTitles ?? [:]
        descriptions = notes.articleDescriptions ?? [:]
        shortTitles = notes.articleShortTitles ?? [:]
        headingShortTitles = notes.headingShortTitles ?? [:]
    }

    /// `other`'s entries win. A fetched title also replaces its previous description, even if absent.
    public func merging(_ other: ChapterTitleArticles, replacingFetchedDescriptions: Bool = false) -> ChapterTitleArticles {
        var out = self
        out.titles.merge(other.titles) { _, new in new }
        out.descriptions.merge(other.descriptions) { _, new in new }
        if replacingFetchedDescriptions {
            for url in other.titles.keys where other.descriptions[url] == nil { out.descriptions[url] = nil }
        }
        out.shortTitles.merge(other.shortTitles) { _, new in new }
        out.headingShortTitles.merge(other.headingShortTitles) { _, new in new }
        return out
    }

    /// Merge `found` into the notes' cache, optionally replacing descriptions for fetched titles.
    public static func merge(_ found: ChapterTitleArticles, into notes: inout EpisodeNotes, replacingFetchedDescriptions: Bool = false) {
        func m(_ a: [String: String]?, _ b: [String: String]) -> [String: String]? {
            b.isEmpty ? a : (a ?? [:]).merging(b) { _, new in new }
        }
        notes.articleTitles = m(notes.articleTitles, found.titles)
        notes.articleDescriptions = m(notes.articleDescriptions, found.descriptions)
        if replacingFetchedDescriptions {
            for url in found.titles.keys where found.descriptions[url] == nil { notes.articleDescriptions?[url] = nil }
        }
        notes.articleShortTitles = m(notes.articleShortTitles, found.shortTitles)
        notes.headingShortTitles = m(notes.headingShortTitles, found.headingShortTitles)
    }
}

public enum ChapterTitleOptionsBuilder {
    /// Up to five spoken or generated titles, followed by one short article and heading.
    /// The full article and heading titles are retained for tooltips.
    public static func options(url: String?, topic: EpisodeNotes.Topic?, articles: ChapterTitleArticles?,
                               spoken: [ChapterTitleOption], excluding existingTitles: [String] = []) -> [ChapterTitleOption] {
        var out: [ChapterTitleOption] = []
        var seen = Set(existingTitles.map(ChapterTitleGenerator.identity))
        func append(_ option: ChapterTitleOption) -> Bool {
            guard (1...4).contains(ArticleTitleShortener.wordCount(option.text)),
                  seen.insert(ChapterTitleGenerator.identity(option.text)).inserted else { return false }
            out.append(option)
            return true
        }
        let context = topic.map { spellingContext(topic: $0, articles: articles) } ?? ""
        for var o in spoken {
            if out.count == 5 { break }
            if !context.isEmpty { o.text = ChapterTitleOptions.correctSpelling(o.text, using: context) }
            o.text = TitleCase.apply(o.text)
            _ = append(o)
        }
        if let articles {
            let urls = [url, topic?.links.first?.url].compactMap { $0 }.filter { !$0.isEmpty }
            for u in urls {
                guard let raw = articles.titles[u] else { continue }
                let short = TitleCase.apply(articles.shortTitles[u] ?? ArticleTitleShortener.shortenByRules(raw))
                if append(.init(source: .article, text: short, detail: URLComponents(string: u)?.host, full: TitleCase.apply(raw))) {
                    break
                }
            }
        }
        if let t = topic {
            let full = TitleCase.apply(ArticleTitleShortener.clean(t.heading))
            let short = TitleCase.apply(articles?.headingShortTitles[t.heading] ?? ArticleTitleShortener.shortenByRules(t.heading))
            _ = append(.init(source: .topic, text: short, detail: t.segment, full: full))
        }
        return out
    }

    /// The topic's own words (heading, text, link texts, linked pages' titles and descriptions),
    /// for fixing sound-alikes in spoken phrases.
    public static func spellingContext(topic t: EpisodeNotes.Topic, articles: ChapterTitleArticles?) -> String {
        var context = [t.heading, t.body, t.detail ?? ""].joined(separator: " ")
        for l in t.links {
            context += " " + l.text + " " + (articles?.titles[l.url] ?? "") + " " + (articles?.descriptions[l.url] ?? "")
        }
        return context
    }

    /// The title an untitled chapter on `topic` falls back to: the heading option (title case).
    public static func fallbackTitle(topic: EpisodeNotes.Topic, articles: ChapterTitleArticles?) -> String {
        let short = TitleCase.apply(articles?.headingShortTitles[topic.heading] ?? ArticleTitleShortener.shortenByRules(topic.heading))
        let full = TitleCase.apply(ArticleTitleShortener.clean(topic.heading))
        var articleTitles: [String] = []
        if let url = topic.links.first?.url, let raw = articles?.titles[url] {
            articleTitles = [TitleCase.apply(articles?.shortTitles[url] ?? ArticleTitleShortener.shortenByRules(raw)), TitleCase.apply(raw)]
        }
        for heading in [short, full] where !heading.isEmpty {
            if !articleTitles.contains(where: { $0.caseInsensitiveCompare(heading) == .orderedSame }) { return heading }
        }
        return TitleCase.apply(topic.heading)
    }

    /// Phrases said from `start` to `end` (seconds on the transcript's timeline) that would make
    /// episode-style titles, best first ("said at m:ss"). Uncorrected; `options` fixes spelling.
    public static func spokenOptions(in transcript: ChapterTranscript, from start: Double, to end: Double,
                                     limit: Int = 3) -> [ChapterTitleOption] {
        let (words, seg) = ChapterTitleOptions.words(in: transcript, from: start, to: end)
        return ChapterTitleOptions.spoken(words, phraseOf: seg, limit: limit).map {
            ChapterTitleOption(source: .spoken, text: $0.text, detail: "said at " + clock($0.time))
        }
    }

    /// "m:ss", or "h:mm:ss" from an hour.
    public static func clock(_ seconds: Double) -> String {
        let whole = Int(max(0, seconds))
        return whole >= 3600 ? String(format: "%d:%02d:%02d", whole / 3600, whole / 60 % 60, whole % 60)
                             : String(format: "%d:%02d", whole / 60, whole % 60)
    }

    /// Each chapter's topic by what is said in it (`NotesMatcher`: in order, monotonic).
    /// `starts`: chapter starts (seconds, ascending); a chapter runs to the next start.
    /// `score`: how well the chapter fits its topic, to compare chapters on the same topic
    /// (`confidence` compares topics within one chapter).
    public static func matchTopics(notes: EpisodeNotes, transcript: ChapterTranscript,
                                   starts: [Double]) -> [(topicID: UUID?, confidence: Double, score: Double)] {
        NotesMatcher.match(topics: notes.topics.map(\.text), transcript: transcript, starts: starts).map { m in
            (m.topic.map { notes.topics[$0].id }, m.topic == nil ? 0 : m.confidence, m.topic.map { m.scores[$0] } ?? 0)
        }
    }

    /// Links whose page titles to fetch: each topic's first link, then the chapters' own links;
    /// once each, and (unless `refetch`) only those not fetched yet.
    public static func linksToFetch(notes: EpisodeNotes?, chapterURLs: [String], known: ChapterTitleArticles?,
                                    refetch: Bool = false) -> [String] {
        var urls: [String] = notes?.topics.compactMap { $0.links.first?.url } ?? []
        urls += chapterURLs.filter { !$0.isEmpty }
        var seen = Set<String>()
        return urls.filter { seen.insert($0).inserted && (refetch || known?.titles[$0] == nil) }
    }

    /// Fetch page titles one link at a time (a handful of links), and make their short titles.
    public static func fetchArticles(_ urls: [String], fetch: @Sendable (URL) async -> ArticlePage?,
                                     shorten: @Sendable (String, String?) async -> String) async -> ChapterTitleArticles {
        var found = ChapterTitleArticles()
        for u in urls {
            guard let url = URL(string: u), let page = await fetch(url), let t = page.title else { continue }
            found.titles[u] = t
            if let d = page.description { found.descriptions[u] = d }
            found.shortTitles[u] = await shorten(t, page.description)
        }
        return found
    }

    /// Short titles for topic headings and fetched article titles that have none yet.
    public static func makeShortTitles(headings: [String], articles: ChapterTitleArticles,
                                       shorten: @Sendable (String, String?) async -> String) async -> ChapterTitleArticles {
        var made = ChapterTitleArticles()
        for h in Set(headings) where !h.isEmpty && articles.headingShortTitles[h] == nil {
            made.headingShortTitles[h] = await shorten(h, nil)
        }
        for (u, t) in articles.titles where articles.shortTitles[u] == nil {
            made.shortTitles[u] = await shorten(t, articles.descriptions[u])
        }
        return made
    }

    /// Whether `makeShortTitles` has anything to do.
    public static func needsShortTitles(headings: [String], articles: ChapterTitleArticles) -> Bool {
        headings.contains { !$0.isEmpty && articles.headingShortTitles[$0] == nil }
            || articles.titles.keys.contains { articles.shortTitles[$0] == nil }
    }
}

/// Chapter title case, the house style of the show's published chapter lists: every word
/// capitalised except small words (a, an, the, and, of, to, in, …) that are neither first
/// nor last. Nothing is ever lower-cased: words with inner capitals or digits (1Password,
/// iOS, DOOM, CVE-2026-1234) stay as they are; each part of a hyphenated word is capitalised.
public enum TitleCase {
    public static let smallWords: Set<String> = ["a", "an", "the", "and", "or", "but", "nor", "of", "to", "in", "on", "at",
                                                 "by", "for", "from", "with", "as", "vs", "via"]

    public static func apply(_ title: String) -> String {
        let tokens = title.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        let wordIndices = tokens.indices.filter { tokens[$0].contains { $0.isLetter || $0.isNumber } }
        guard let first = wordIndices.first, let last = wordIndices.last else { return title }
        return tokens.indices.map { i -> String in
            let token = tokens[i]
            guard wordIndices.contains(i) else { return token }
            let core = token.trimmingCharacters(in: .letters.inverted).lowercased()
            if i != first, i != last, smallWords.contains(core), !hasCapital(token) { return token }
            return token.split(separator: "-", omittingEmptySubsequences: false).map { capitalize(String($0)) }.joined(separator: "-")
        }.joined(separator: " ")
    }

    private static func hasCapital(_ s: String) -> Bool { s.contains { $0.isUppercase } }

    /// Upper-cases the first letter of a word, unless it has a digit or a capital after its first letter.
    static func capitalize(_ word: String) -> String {
        guard let i = word.firstIndex(where: \.isLetter) else { return word }
        if word.contains(where: \.isNumber) || word[word.index(after: i)...].contains(where: \.isUppercase) { return word }
        return word.replacingCharacters(in: i...i, with: word[i].uppercased())
    }
}

public enum ChapterTitleOptions {
    /// Fixes sound-alike transcription errors in a spoken phrase using the topic's own
    /// spelling: "Truck Breaks" in a topic about trailer brakes becomes "Truck Brakes".
    /// A word is replaced only when it doesn't occur in the topic text, a topic word sounds
    /// the same (same first letter, same consonant skeleton), and their lengths are close.
    public static func correctSpelling(_ phrase: String, using context: String) -> String {
        let vocab = context.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "\u{2019}" })
            .map { String($0) }.filter { $0.count >= 3 }
        let lower = Set(vocab.map { $0.lowercased() })
        var byKey: [String: String] = [:]
        for w in vocab { let k = soundKey(w); if byKey[k] == nil { byKey[k] = w.lowercased() } }
        return phrase.split(separator: " ", omittingEmptySubsequences: false).map { token -> String in
            let word = String(token)
            let core = word.trimmingCharacters(in: .letters.inverted)
            guard core.count >= 3, !lower.contains(core.lowercased()),
                  let fix = byKey[soundKey(core)], abs(fix.count - core.count) <= 2,
                  fix.first == core.lowercased().first else { return word }
            // Contractions and their apostrophe-free homographs are distinct words.
            let original = core.lowercased().replacingOccurrences(of: "’", with: "'")
            let replacement = fix.replacingOccurrences(of: "’", with: "'")
            let withoutApostrophes = original.replacingOccurrences(of: "'", with: "")
            if original != replacement, TitleCandidates.functionEdge.contains(withoutApostrophes),
               withoutApostrophes == replacement.replacingOccurrences(of: "'", with: "") { return word }
            // keep the phrase's capitalisation
            let cased = core.first!.isUppercase ? fix.prefix(1).uppercased() + fix.dropFirst() : fix
            return word.replacingOccurrences(of: core, with: cased)
        }.joined(separator: " ")
    }

    /// A rough sound key: lowercase, common spellings of one sound merged, vowels (after the
    /// first letter) and doubled letters dropped. "breaks" and "brakes" both give "brks".
    public static func soundKey(_ word: String) -> String {
        var w = word.lowercased().filter { $0.isLetter }
        for (a, b) in [("ph", "f"), ("ck", "k"), ("qu", "kw"), ("wr", "r"), ("kn", "n"), ("gh", ""), ("ce", "se"), ("ci", "si"), ("cy", "sy")] {
            w = w.replacingOccurrences(of: a, with: b)
        }
        w = w.replacingOccurrences(of: "c", with: "k").replacingOccurrences(of: "z", with: "s")
        guard let first = w.first else { return "" }
        var out = String(first)
        for ch in w.dropFirst() where !"aeiouyhw".contains(ch) && ch != out.last { out.append(ch) }
        return out
    }

    /// Episode-title-style phrases said inside a chapter (AutoEditTitles' ranker on just
    /// those words), best first.
    public static func spoken(_ words: [ChapterTranscript.Word], phraseOf: [Int], limit: Int = 3) -> [TitleSuggester.Suggestion] {
        let tw = zip(words, phraseOf).compactMap { w, seg -> TitleTranscript.Word? in
            let text = w.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : TitleTranscript.Word(text: text, start: w.start, end: w.end, segment: seg)
        }
        guard tw.count >= 20 else { return [] }
        let t = TitleTranscript(engine: "edited", duration: (tw.last?.end ?? 0), words: tw)
        return TitleSuggester(count: limit).rank(t, limit: limit)
    }

    /// Words of the transcript from `start` to `end` (seconds) with their phrase numbers.
    public static func words(in t: ChapterTranscript, from start: Double, to end: Double) -> ([ChapterTranscript.Word], [Int]) {
        var words: [ChapterTranscript.Word] = [], seg: [Int] = []
        for (i, p) in t.phrases.enumerated() where p.end >= start && p.start < end {
            for w in p.words where (w.start + w.end) / 2 >= start && (w.start + w.end) / 2 < end {
                words.append(w); seg.append(i)
            }
        }
        return (words, seg)
    }
}

extension ChapterTranscript {
    /// A file's transcript from "Suggest Titles" (`TitleTranscript`): its segments become phrases.
    public init(titleTranscript t: TitleTranscript, audioSHA256: String) {
        let phrases = t.segments.map { seg in
            Phrase(words: seg.map { Word(text: " " + $0.text, start: $0.start, end: $0.end) })
        }
        self.init(audioSHA256: audioSHA256, duration: t.duration, recognizer: t.engine, locale: "en-US", phrases: phrases)
    }
}

/// The chapter title options the user picked in CastSnip's main window, as labels: one file
/// per episode audio (by SHA-256) in Application Support/AutoEdit/ChapterTitleLabels, like
/// `TitleLabelLog` for episode titles. (The multitrack editor records its picks on each
/// `ChapterMark`, `titleSource`/`titleOption`, in its review file.)
///
/// `Pick.outcome`: `picked` (kept as offered) or `picked_edited` (edited to `finalTitle` after).
public struct ChapterTitleLabelLog: Codable, Sendable, Equatable {
    public struct Pick: Codable, Sendable, Equatable {
        public var id: UUID
        public var time: Date
        public var updated: Date
        /// The chapter's range (seconds) and its index among the file's chapters.
        public var chapterStart: Double
        public var chapterEnd: Double
        public var chapterIndex: Int
        public var titleBefore: String
        public var chosen: ChapterTitleOption
        /// All options shown, in order.
        public var offered: [ChapterTitleOption]
        public var chapterURL: String?
        public var topicHeading: String?
        /// "editor" (from the multitrack editor's mix), "match", "user"; nil without a topic.
        public var topicSource: String?
        public var notesSHA256: String?
        /// "editor", "suggest-titles", "transcribed", "edited" (where the spoken phrases came from).
        public var transcriptSource: String?
        public var finalTitle: String
        public var outcome: String
    }

    public var format = "autoedit-chapter-title-labels"
    public var formatVersion = 1
    public var app: String
    public var audioSHA256: String
    public var audioName: String
    public var picks: [Pick] = []

    public init(app: String, audioSHA256: String, audioName: String) {
        self.app = app; self.audioSHA256 = audioSHA256; self.audioName = audioName
    }

    @discardableResult
    public mutating func pick(_ chosen: ChapterTitleOption, offered: [ChapterTitleOption], chapterStart: Double, chapterEnd: Double,
                              chapterIndex: Int, titleBefore: String, chapterURL: String? = nil, topicHeading: String? = nil,
                              topicSource: String? = nil, notesSHA256: String? = nil, transcriptSource: String? = nil,
                              now: Date = Date()) -> UUID {
        let p = Pick(id: UUID(), time: now, updated: now, chapterStart: chapterStart, chapterEnd: chapterEnd, chapterIndex: chapterIndex,
                     titleBefore: titleBefore, chosen: chosen, offered: offered, chapterURL: chapterURL, topicHeading: topicHeading,
                     topicSource: topicSource, notesSHA256: notesSHA256, transcriptSource: transcriptSource,
                     finalTitle: chosen.text, outcome: "picked")
        picks.append(p)
        return p.id
    }

    /// The chapter's title as it is now (edited after the pick).
    public mutating func titleChanged(pick id: UUID, to title: String, now: Date = Date()) {
        guard let i = picks.firstIndex(where: { $0.id == id }), picks[i].finalTitle != title else { return }
        picks[i].finalTitle = title
        picks[i].outcome = title == picks[i].chosen.text ? "picked" : "picked_edited"
        picks[i].updated = now
    }

    public static func fileName(audioSHA256: String) -> String { "chapter-titles-\(audioSHA256.prefix(16)).json" }

    public static func load(app: String, audioSHA256: String, audioName: String, in directory: URL) -> ChapterTitleLabelLog {
        let url = directory.appendingPathComponent(fileName(audioSHA256: audioSHA256))
        if let data = try? Data(contentsOf: url), let log = try? JSONDecoder.iso.decode(ChapterTitleLabelLog.self, from: data),
           log.audioSHA256 == audioSHA256 {
            return log
        }
        return ChapterTitleLabelLog(app: app, audioSHA256: audioSHA256, audioName: audioName)
    }

    public func save(in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(self).write(to: directory.appendingPathComponent(Self.fileName(audioSHA256: audioSHA256)), options: .atomic)
    }
}

extension JSONDecoder {
    fileprivate static var iso: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
