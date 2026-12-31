import AutoEditKit
import AutoEditTitles
import Foundation
import FoundationModels
import NaturalLanguage

// The episode summary (the RSS description), shared by CastSnip's windows: one short
// paragraph drafted on device from the chapters, the notes, the linked articles and a few
// words said in each chapter, then the chapter list, built exactly as the show's feed has it:
//
//   <p>Paragraph.</p> <ul> <li>0:00 - Intro</li> <li>6:31 - <a href="URL" target="_blank" rel="noopener">Title</a></li> </ul>
//
// The paragraph must stay grounded (every name it uses is in the inputs). What the hosts are
// up to is drafted on its own from the intro and the notes' Intro topic, for the user to check;
// without either, or when that draft fails, it opens with a placeholder for the user to fill in.
// UI-free; the language model is injected (`EpisodeSummaryDrafter.Generate`).

/// One chapter of the list: its start on the file's timeline, title and link.
public struct EpisodeSummaryChapter: Codable, Sendable, Equatable {
    public var start: Double
    public var title: String
    public var url: String?

    public init(start: Double, title: String, url: String? = nil) {
        self.start = start; self.title = title; self.url = url
    }
}

// MARK: - HTML

/// The description's HTML in the shape the show's feed uses.
public enum EpisodeSummaryHTML {
    /// The list's first entry when the chapters don't start with one at 0:00 (or it has no title).
    public static let introTitle = "Intro"

    /// `<ul> <li>0:00 - Intro</li> <li>m:ss - <a href="URL" target="_blank" rel="noopener">Title</a></li> … </ul>`.
    /// Chapters are sorted by start; the first is "Intro" at 0:00 (added when missing; an
    /// untitled first chapter is called Intro). Chapters without a link are plain text.
    public static func chapterList(_ chapters: [EpisodeSummaryChapter]) -> String {
        var list = chapters.sorted { $0.start < $1.start }
        if list.first.map({ $0.start >= 1 }) ?? true {
            list.insert(EpisodeSummaryChapter(start: 0, title: introTitle), at: 0)
        } else {
            list[0].start = 0
        }
        let items = list.enumerated().map { i, c -> String in
            var title = text(c.title)
            if title.isEmpty { title = i == 0 ? introTitle : "Chapter \(i + 1)" }
            let time = ChapterTitleOptionsBuilder.clock(c.start)
            if let u = c.url.map(href), !u.isEmpty {
                return "<li>\(time) - <a href=\"\(u)\" target=\"_blank\" rel=\"noopener\">\(title)</a></li>"
            }
            return "<li>\(time) - \(title)</li>"
        }
        return "<ul> " + items.joined(separator: " ") + " </ul>"
    }

    /// The whole description: `<p>paragraph</p> <ul>…</ul>`.
    public static func compose(paragraph: String, chapters: [EpisodeSummaryChapter]) -> String {
        compose(paragraph: paragraph, chapterList: chapterList(chapters))
    }

    public static func compose(paragraph: String, chapterList: String) -> String {
        let p = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
        return p.isEmpty ? chapterList : "<p>\(p)</p> \(chapterList)"
    }

    /// The summary with its chapter list (the last `<ul>…</ul>`) rebuilt from `chapters`;
    /// everything else (the paragraph) is kept. A summary without a list gets one at the end;
    /// plain text is put in a paragraph first.
    public static func replacingChapterList(in summary: String, with chapters: [EpisodeSummaryChapter]) -> String {
        let list = chapterList(chapters)
        if let r = lastList(in: summary) {
            return summary.replacingCharacters(in: r, with: list)
        }
        let s = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return list }
        if s.range(of: #"<[a-zA-Z][^>]*>"#, options: .regularExpression) != nil { return s + " " + list }
        return compose(paragraph: s, chapterList: list)
    }

    /// The range of the summary's last `<ul>…</ul>`.
    static func lastList(in s: String) -> Range<String.Index>? {
        guard let start = s.range(of: "<ul", options: [.backwards, .caseInsensitive]),
              let end = s.range(of: "</ul>", options: .caseInsensitive, range: start.upperBound..<s.endIndex) else { return nil }
        return start.lowerBound..<end.upperBound
    }

    /// The paragraph's text: inside the first `<p>…</p>`, else the text before the list (tags removed).
    public static func paragraph(in summary: String) -> String {
        let s: String
        if let r = summary.range(of: #"<p[^>]*>([\s\S]*?)</p>"#, options: [.regularExpression, .caseInsensitive]) {
            s = String(summary[r])
        } else if let l = lastList(in: summary) {
            s = String(summary[..<l.lowerBound])
        } else {
            s = summary
        }
        return s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// For comparing descriptions: runs of whitespace become one space, and the feed's
    /// line-wrapping inside tags (`href= "…"`) is undone.
    public static func normalized(_ html: String) -> String {
        html.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s*=\s*""#, with: "=\"", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// The chapters of a description's list (`m:ss - <a href="URL">Title</a>` or `m:ss - Title`).
    public static func chapters(in summary: String) -> [EpisodeSummaryChapter] {
        guard let r = lastList(in: summary) else { return [] }
        let list = normalized(String(summary[r]))
        guard let re = try? NSRegularExpression(pattern: #"<li>\s*(\d+(?::\d\d){1,2})\s*-\s*(.*?)</li>"#, options: [.caseInsensitive]) else { return [] }
        let ns = list as NSString
        return re.matches(in: list, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard let start = seconds(ns.substring(with: m.range(at: 1))) else { return nil }
            let body = ns.substring(with: m.range(at: 2))
            var url: String?
            if let h = body.range(of: #"href="([^"]*)""#, options: .regularExpression) {
                url = String(body[h].dropFirst(6).dropLast())
            }
            let title = body.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            return EpisodeSummaryChapter(start: start, title: unescape(title), url: url)
        }
    }

    /// "m:ss" or "h:mm:ss" in seconds.
    public static func seconds(_ clock: String) -> Double? {
        let parts = clock.split(separator: ":").compactMap { Int($0) }
        guard parts.count >= 2, parts.count == clock.split(separator: ":").count else { return nil }
        return Double(parts.reduce(0) { $0 * 60 + $1 })
    }

    /// Link text as the feed has it: `&` and quotes as typed; only `<` and `>` escaped.
    static func text(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    /// The URL as written (the feed keeps `&` in query strings); quotes and spaces encoded.
    static func href(_ url: String) -> String {
        url.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\"", with: "%22").replacingOccurrences(of: " ", with: "%20")
            .replacingOccurrences(of: "<", with: "%3C").replacingOccurrences(of: ">", with: "%3E")
    }
}

// MARK: - Inputs

/// What the paragraph is drafted from (also stored with the labels).
public struct EpisodeSummaryInputs: Codable, Sendable, Equatable {
    /// One chapter after the intro: the topic it covers.
    public struct Topic: Codable, Sendable, Equatable {
        public var chapterTitle: String
        public var start: Double
        public var url: String?
        public var notesHeading: String?
        public var notesBody: String?
        public var articleTitle: String?
        public var articleDescription: String?
        /// A few words said at the start of the chapter.
        public var said: String?
        /// In the show's "For fun" part (the notes' segment, else the last two of four or more).
        public var forFun: Bool
        /// The chapter title as it reads mid-sentence (nil: use the chapter title).
        public var proseTitle: String?

        public init(chapterTitle: String, start: Double, url: String? = nil, notesHeading: String? = nil, notesBody: String? = nil,
                    articleTitle: String? = nil, articleDescription: String? = nil, said: String? = nil, forFun: Bool = false) {
            self.chapterTitle = chapterTitle; self.start = start; self.url = url; self.notesHeading = notesHeading
            self.notesBody = notesBody; self.articleTitle = articleTitle; self.articleDescription = articleDescription
            self.said = said; self.forFun = forFun
        }
    }

    public var episodeTitle: String?
    /// All chapters, as the list shows them.
    public var chapters: [EpisodeSummaryChapter]
    public var topics: [Topic]
    /// What the hosts are up to, from the notes' Intro topic.
    public var hostsNote: String?
    /// Past paragraphs (topics part) as style examples.
    public var examples: [String]
    /// "editor", "suggest-titles", "transcribed" or nil (where `said` came from).
    public var transcriptSource: String?
    public var notesFile: String?
    /// The hosts' first names (from the episode's Artist or the show's authors); empty: unnamed.
    public var hosts: [String]

    public init(episodeTitle: String? = nil, chapters: [EpisodeSummaryChapter], topics: [Topic], hostsNote: String? = nil,
                examples: [String] = EpisodeSummaryStyle.examples(), transcriptSource: String? = nil, notesFile: String? = nil,
                hosts: [String] = []) {
        self.episodeTitle = episodeTitle; self.chapters = chapters; self.topics = topics; self.hostsNote = hostsNote
        self.examples = examples; self.transcriptSource = transcriptSource; self.notesFile = notesFile; self.hosts = hosts
    }

    /// Labels saved before hosts were stored decode with no hosts.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(episodeTitle: try c.decodeIfPresent(String.self, forKey: .episodeTitle),
                  chapters: try c.decode([EpisodeSummaryChapter].self, forKey: .chapters),
                  topics: try c.decode([Topic].self, forKey: .topics),
                  hostsNote: try c.decodeIfPresent(String.self, forKey: .hostsNote),
                  examples: try c.decode([String].self, forKey: .examples),
                  transcriptSource: try c.decodeIfPresent(String.self, forKey: .transcriptSource),
                  notesFile: try c.decodeIfPresent(String.self, forKey: .notesFile),
                  hosts: try c.decodeIfPresent([String].self, forKey: .hosts) ?? [])
    }

    /// Words of the transcript at the start of each chapter.
    public static let saidWords = 25
    static let bodyLimit = 220

    /// Inputs from the episode's chapters and whatever else there is.
    ///
    /// - Parameters:
    ///   - chapterTopics: each chapter's notes topic (by index in start order; nil entries: none).
    ///     Without it, topics are matched by what is said (`ChapterTitleOptionsBuilder.matchTopics`).
    ///   - articles: fetched page titles and descriptions by URL.
    public static func make(chapters: [EpisodeSummaryChapter], episodeTitle: String? = nil, notes: EpisodeNotes? = nil,
                            chapterTopics: [UUID?]? = nil, articles: ChapterTitleArticles? = nil, transcript: ChapterTranscript? = nil,
                            transcriptSource: String? = nil, examples: [String] = EpisodeSummaryStyle.examples(),
                            hosts: [String] = []) -> EpisodeSummaryInputs {
        let sorted = chapters.sorted { $0.start < $1.start }
        var topicIDs: [UUID?] = chapterTopics ?? []
        if topicIDs.count != sorted.count {
            if let notes, let transcript, !sorted.isEmpty {
                topicIDs = ChapterTitleOptionsBuilder.matchTopics(notes: notes, transcript: transcript, starts: sorted.map(\.start)).map(\.topicID)
            } else {
                topicIDs = Array(repeating: nil, count: sorted.count)
            }
        }
        let introIndex: Int? = sorted.first.flatMap { c in
            c.start < 1 && (c.title.trimmingCharacters(in: .whitespaces).isEmpty || isIntro(c.title)) ? 0 : nil
        }
        let notesIntro = notes?.topics.first { isIntro($0.segment ?? "") || isIntro($0.heading) }
        var hostsNote: String?
        if let t = notesIntro {
            let text = clip([t.heading, t.detail ?? t.body].filter { !$0.isEmpty && !isIntro($0) }.joined(separator: ". "), 300)
            if !text.isEmpty { hostsNote = text }
        }
        let funFromNotes = notes?.topics.contains { isFun($0) } ?? false
        var topics: [Topic] = []
        for (i, c) in sorted.enumerated() where i != introIndex {
            let end = i + 1 < sorted.count ? sorted[i + 1].start : (transcript?.duration ?? c.start + 600)
            // the notes' Intro is the hosts' note, never a topic
            let nt = notes?.topic(topicIDs[i]).flatMap { $0.id == notesIntro?.id ? nil : $0 }
            let urls = [c.url, nt?.links.first?.url].compactMap { $0 }.filter { !$0.isEmpty }
            let articleURL = urls.first { articles?.titles[$0] != nil }
            var said: String?
            if let transcript {
                let (words, _) = ChapterTitleOptions.words(in: transcript, from: c.start, to: end)
                let text = ChapterText.join(words.prefix(saidWords).map(\.text))
                said = text.isEmpty ? nil : text
            }
            topics.append(Topic(chapterTitle: c.title.trimmingCharacters(in: .whitespacesAndNewlines), start: c.start,
                                url: c.url.flatMap { $0.isEmpty ? nil : $0 }, notesHeading: nt?.heading,
                                notesBody: nt.map { clip($0.body, bodyLimit) }.flatMap { $0.isEmpty ? nil : $0 },
                                articleTitle: articleURL.flatMap { articles?.titles[$0] },
                                articleDescription: articleURL.flatMap { articles?.descriptions[$0] }.map { clip($0, bodyLimit) },
                                said: said, forFun: nt.map(isFun) ?? false))
        }
        if !funFromNotes, topics.count >= 4 {
            for i in topics.indices.suffix(2) { topics[i].forFun = true }
        }
        // the episode's own text (every notes topic and the whole transcript) decides which title words are names
        var evidence = notes?.topics.map { $0.detail ?? $0.body } ?? []
        if let transcript {
            let (words, _) = ChapterTitleOptions.words(in: transcript, from: 0, to: transcript.duration)
            evidence.append(ChapterText.join(words.map(\.text)))
        }
        evidence.removeAll { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !evidence.isEmpty {
            let casing = CasingEvidence(evidence)
            for i in topics.indices { topics[i].proseTitle = casing.sentenceCase(topics[i].chapterTitle) }
        }
        return EpisodeSummaryInputs(episodeTitle: episodeTitle, chapters: sorted, topics: topics, hostsNote: hostsNote,
                                    examples: examples, transcriptSource: transcript == nil ? nil : transcriptSource,
                                    notesFile: notes?.fileName, hosts: hosts)
    }

    /// Words of the intro the hosts' line is drafted from.
    static let introWords = 900

    /// What is said from 0:00 to the first topic chapter, with the hosts' names as configured (nil: nothing).
    /// Not stored in the inputs: they are saved with the labels, and the intro's transcript is not.
    public func introText(_ transcript: ChapterTranscript?) -> String? {
        guard let transcript, let end = topics.first?.start else { return nil }
        let (words, _) = ChapterTitleOptions.words(in: transcript, from: 0, to: end)
        let text = ChapterText.join(words.prefix(Self.introWords).map(\.text))
            .split(whereSeparator: \.isWhitespace).prefix(Self.introWords).joined(separator: " ")
        return text.isEmpty ? nil : Self.spellingHosts(hosts, in: text)
    }

    /// Repair the first word of personal names one letter off a host's; names with a hyphen or an
    /// apostrophe are compared whole. Leave surnames, non-personal entities, names as close to two hosts
    /// and words that also occur in lowercase (except directly after "host", "I'm" or "I am") alone.
    static func spellingHosts(_ hosts: [String], in text: String) -> String {
        guard !hosts.isEmpty else { return text }
        let hosts = Set(hosts)
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        var personalNames: [NSRange] = []
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType,
                             options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, range in
            if tag == .personalName { personalNames.append(NSRange(range, in: text)) }
            return true
        }
        // Match complete words within the tagged spans, so a compound is never repaired in pieces.
        // A possessive ending is not part of the word.
        let pattern = #"(?<![\w-])\p{L}[\p{L}\p{M}]*(?:(?!'s\b)[-']\p{L}[\p{L}\p{M}]*)*(?![\w-])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        func straight(_ s: String) -> String { s.replacingOccurrences(of: "\u{2019}", with: "'") }
        let plain = straight(text)   // the same length, so its ranges are the text's
        let ns = plain as NSString
        let spans = regex.matches(in: plain, range: NSRange(location: 0, length: ns.length))
        let words = Set(spans.map { ns.substring(with: $0.range) })
        let configured = Set(hosts.map { straight($0).lowercased() })
        // The words after the first of a tagged name, or directly after a tagged host's name, are surnames.
        // The tag may start inside the preceding compound word.
        var surnames = Set<String>()
        for (previous, span) in zip(spans, spans.dropFirst()) {
            let taggedSurname = personalNames.contains {
                NSIntersectionRange($0, span.range) == span.range && NSIntersectionRange($0, previous.range).length > 0
            }
            let followsHost = NSMaxRange(previous.range) + 1 == span.range.location
                && configured.contains(ns.substring(with: previous.range).lowercased())
                && personalNames.contains { NSIntersectionRange($0, previous.range) == previous.range }
            if taggedSurname || followsHost {
                surnames.insert(ns.substring(with: span.range))
            }
        }
        let out = NSMutableString(string: text)
        for span in spans.reversed() {
            let name = ns.substring(with: span.range)
            let introduced = ns.substring(to: span.range.location)
                .range(of: #"(?<![\w'-])(?:host|I'm|I am) $"#, options: [.regularExpression, .caseInsensitive]) != nil
            guard name.first?.isUppercase == true, name != name.uppercased(), !configured.contains(name.lowercased()), !surnames.contains(name),
                  introduced || !words.contains(name.lowercased()), !EpisodeSummaryGrounding.allowed.contains(name.lowercased()),
                  personalNames.contains(where: { NSIntersectionRange($0, span.range) == span.range }) else { continue }
            let close = hosts.filter { FlaggedWordDetector.levenshtein(straight($0).lowercased(), name.lowercased(), limit: 1) == 1 }
            guard close.count == 1, let host = close.first else { continue }
            out.replaceCharacters(in: span.range, with: host)
        }
        return out as String
    }

    static func isIntro(_ s: String) -> Bool {
        s.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
            .range(of: #"^intro(duction)?$"#, options: .regularExpression) != nil
    }

    /// Takes the first word of each author, splitting on commas, "&" and the word "and" (any case).
    public static func hosts(fromAuthors authors: String) -> [String] {
        authors.replacingOccurrences(of: #"\band\b|&"#, with: ",", options: [.regularExpression, .caseInsensitive])
            .split(separator: ",")
            .compactMap { $0.split(whereSeparator: \.isWhitespace).first.map(String.init) }
    }

    static func isFun(_ t: EpisodeNotes.Topic) -> Bool {
        ((t.segment ?? "") + " " + t.heading).lowercased().range(of: #"\bfun\b|efun|jfun"#, options: .regularExpression) != nil
    }

    static func clip(_ s: String, _ n: Int) -> String {
        let t = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        guard t.count > n else { return t }
        let cut = t.prefix(n)
        return (cut.range(of: " ", options: .backwards).map { String(cut[..<$0.lowerBound]) } ?? String(cut)) + "…"
    }

    /// The words the episode capitalizes on their own mid-sentence, by lowercased word (a capital
    /// anywhere counts, as in "eBay"). Two or more capitalized words in a row mid-sentence are a
    /// name of several words, and none of them counts. A colon ends a sentence, like . ! and ?
    struct CasingEvidence {
        private static let edge = CharacterSet.punctuationCharacters.union(.symbols)
        private static let abbreviatedTitles: Set<String> = ["capt", "col", "dr", "gen", "gov", "jr", "lt", "mr", "mrs", "ms",
                                                             "prof", "rep", "rev", "sen", "sgt", "sr", "st"]
        private var named = Set<String>()

        init(_ evidence: [String]) {
            for line in evidence.flatMap({ $0.split(whereSeparator: \.isNewline) }) {
                var start = true
                var run: [String] = []
                for token in line.split(whereSeparator: \.isWhitespace) {
                    let word = token.trimmingCharacters(in: Self.edge)
                    let ending = token.reversed().prefix { !$0.isLetter && !$0.isNumber }.lazy.filter { ".!?:".contains($0) }
                    if word.isEmpty {
                        start = start || !ending.isEmpty
                    } else {
                        let key = word.lowercased()
                        if !start, word.contains(where: \.isUppercase) { run.append(key) } else { endRun(&run) }
                        // A single period can belong to a title, an initial, or an abbreviation like e.g.
                        let abbreviation = ending.elementsEqual(".")
                            && (Self.abbreviatedTitles.contains(key) || word.wholeMatch(of: /\p{L}(?:\.\p{L})*/) != nil)
                        start = !ending.isEmpty && !abbreviation
                    }
                    if start { endRun(&run) }
                }
                endRun(&run)
            }
        }

        /// Ends a run of capitalized words and records it if it contains a single word.
        private mutating func endRun(_ run: inout [String]) {
            if run.count == 1 { named.insert(run[0]) }
            run.removeAll()
        }

        /// Lowercases a capitalized title word unless the evidence capitalizes it on its own
        /// mid-sentence. Keeps all-capital words, inner capitals, digits, punctuation and the title's whitespace.
        func sentenceCase(_ title: String) -> String {
            var result = ""
            var end = title.startIndex
            for token in title.split(whereSeparator: \.isWhitespace) {
                result += title[end..<token.startIndex]
                end = token.endIndex
                let word = token.trimmingCharacters(in: Self.edge)
                if word.first?.isUppercase == true, !word.dropFirst().contains(where: \.isUppercase), !word.contains(where: \.isNumber),
                   word != word.uppercased(), !named.contains(word.lowercased()) {
                    result += token.lowercased()
                } else {
                    result += token
                }
            }
            result += title[end...]
            return result
        }
    }

    /// Everything the paragraph may draw names from.
    public var sourceTexts: [String] {
        var out = [episodeTitle ?? "", hostsNote ?? ""] + chapters.map(\.title)
        for t in topics {
            out += [t.chapterTitle, t.notesHeading ?? "", t.notesBody ?? "", t.articleTitle ?? "", t.articleDescription ?? "", t.said ?? ""]
        }
        return out.filter { !$0.isEmpty }
    }
}

// MARK: - Style

/// The show's own paragraphs, as style examples (episodes 455–464, from the public feed).
/// Only the part after the hosts' line is shown to the model, so it never learns to write
/// one; held-out episodes 465–468 are never used.
public enum EpisodeSummaryStyle {
    public static let library: [(episode: Int, hosts: String, topics: String)] = [
        (464, "Eric is writing two more apps, and Jon gets a working bathroom.",
         "Apple command line tools are not only still vulnerable to eMudhra, if you fixed it before, please fix again after any Apple patch. PHP devs/hosters had a rough October, and Tailscale released fixes for Tailworm. Finally, Cohere shows an open weight model emitting posting code to China 'infrequently' even when not prompted. For fun you should see Wildwood in theatres, and a couple of steps closer to understanding silk production in spiders."),
        (462, "Jon spends the weekend down for the count and Eric still declutters. (Both look forward to The Princess Bride at the Oregon Symphony.).",
         "Claude Code is used in Cyber Campaign, the worst password (and monitoring) ever (?) for Denmark's population register, and Anthropic's experimentation with self replicating AI. Have fun with Unusual Suspects and the oldest known land animal (Jonathan!)."),
        (458, "Eric reads and one of Jon's dogs has a vet scare.",
         "A Zero Click Zero Day on Pixel phones, and a third party Twitch Chrome extension harvesting bearer tokens. For fun we have the Nikon small world (in motion!) and what happens after a dinosaur eats a bird that ate a fish."),
        (455, "Eric wraps up his latest app, and Jon finishes his latest project.",
         "Half a million Californians have signed up for DROP so far, Botnets in your car, and Ring's new encrypted video strategy. For fun you can make your own Raspberry Pi Cyberdeck or check out NASA's latest Dish."),
        (461, "Eric and Jon are on the road again -- Jon back from a trip (sailing!?) and Eric does fall cleaning.",
         "Agents are abusing wiki[mp]edia and Chrome has another serious issue warranting a quick patch. For fun we have bizarre 80s ad choices for non-existent hardware, and the Schooner Adventuress."),
        (459, "Eric rides the rails and Jon fishes the seas.",
         "A NightmareStresser is powered off and your favorite bands \"never before heard bootleg\" might be AI. Scientists name a new snake after Slash and archaeologists uncover 38 people in an unlooted tomb."),
    ]

    /// `count` examples (topics part), leaving out `excluding` (an episode being evaluated).
    public static func examples(count: Int = 3, excluding: Set<Int> = []) -> [String] {
        Array(library.filter { !excluding.contains($0.episode) }.prefix(count).map(\.topics))
    }
}

// MARK: - Grounding

/// The paragraph's checks: names (capitalised words, product and company names, numbers)
/// must appear in the inputs; the hosts are mentioned only when the notes say what they're up to.
public enum EpisodeSummaryGrounding {
    /// Capitalised words that are fine anywhere.
    static let allowed: Set<String> = ["i", "for", "fun", "finally", "also", "plus", "and", "but", "meanwhile", "then", "ok"]

    /// Names in `text`: words with an inner capital or a digit, numbers of two or more digits,
    /// and capitalised words not at a sentence start (there, only words tagged as names).
    public static func entities(in text: String) -> [String] {
        var out: [String] = []
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { r, _ in
            let sentence = String(text[r])
            let names = taggedNames(sentence)
            for (i, w) in ArticleTitleShortener.tokens(sentence).enumerated() {
                guard !allowed.contains(w.lowercased()) else { continue }
                let digits = w.allSatisfy(\.isNumber)
                if digits { if w.count >= 2 { out.append(w) }; continue }
                if ArticleTitleShortener.isBrand(w) { out.append(w); continue }
                guard w.first?.isUppercase == true else { continue }
                if i > 0 || names.contains(w) || (w.count >= 2 && w.allSatisfy { $0.isUppercase || $0.isNumber }) { out.append(w) }
            }
            return true
        }
        return out
    }

    static func taggedNames(_ sentence: String) -> Set<String> {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = sentence
        var names = Set<String>()
        tagger.enumerateTags(in: sentence.startIndex..<sentence.endIndex, unit: .word, scheme: .nameType,
                             options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, r in
            if let tag, [.personalName, .placeName, .organizationName].contains(tag) {
                ArticleTitleShortener.tokens(String(sentence[r])).forEach { names.insert($0) }
            }
            return true
        }
        return names
    }

    /// The names in `text` that no input mentions (case and simple inflections aside).
    public static func ungrounded(_ text: String, sources: [String]) -> [String] {
        let pool = Set(sources.flatMap(ArticleTitleShortener.tokens))
        let lower = Set(pool.map { $0.lowercased() })
        var seen = Set<String>()
        return entities(in: text).filter { e in
            guard seen.insert(e.lowercased()).inserted else { return false }
            if lower.contains(e.lowercased()) { return false }
            if e.allSatisfy(\.isNumber) { return true }
            return !pool.contains { ArticleTitleShortener.sameWord($0, e) }
        }
    }

    /// Matches host names in any case, with no adjacent word characters.
    public static func mentionsHosts(_ text: String, hosts: [String]) -> Bool {
        let names = hosts.filter { !$0.isEmpty }.map(NSRegularExpression.escapedPattern(for:))
        guard !names.isEmpty else { return false }
        let pattern = #"(?<!\w)(?:"# + names.joined(separator: "|") + #")(?!\w)"#
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Per topic, whether the paragraph mentions it: shares a content word with the chapter
    /// title (`strict`), or with the chapter title, notes heading or article title.
    public static func coverage(_ paragraph: String, topics: [EpisodeSummaryInputs.Topic], strict: Bool = false) -> [Bool] {
        let words = contentWords(paragraph)
        return topics.map { t in
            let keys = contentWords(strict ? t.chapterTitle : [t.chapterTitle, t.notesHeading ?? "", t.articleTitle ?? ""].joined(separator: " "))
            return keys.contains { k in words.contains { ArticleTitleShortener.sameWord($0, k) } }
        }
    }

    static func contentWords(_ s: String) -> [String] {
        ArticleTitleShortener.tokens(s).filter { w in
            !ArticleTitleShortener.stopwords.contains(w.lowercased()) && (w.count >= 3 || ArticleTitleShortener.isBrand(w) || w.allSatisfy(\.isUppercase))
        }
    }

    /// Whether any run of four words occurs twice.
    public static func repeatsItself(_ s: String) -> Bool {
        let w = ArticleTitleShortener.tokens(s).map { $0.lowercased() }
        guard w.count >= 8 else { return false }
        var seen = Set<String>()
        for i in 0...(w.count - 4) where !seen.insert(w[i..<i + 4].joined(separator: " ")).inserted { return true }
        return false
    }

    public static func wordCount(_ s: String) -> Int { s.split(whereSeparator: \.isWhitespace).count }
}

// MARK: - Drafting

/// A suggested description: the paragraph (model or template) and the chapter list.
public struct EpisodeSummaryDraft: Codable, Sendable, Equatable {
    public enum Source: String, Codable, Sendable { case model, template }

    /// One answer from the model and why it wasn't used (if it wasn't).
    public struct Attempt: Codable, Sendable, Equatable {
        public var text: String
        public var problems: [String]
    }

    public var paragraph: String
    public var chapterList: String
    public var source: Source
    public var attempts: [Attempt]
    /// The paragraph opens with `EpisodeSummaryDrafter.hostsPlaceholder` (to fill in), else with a drafted hosts' line (to check).
    public var hasHostsPlaceholder: Bool
    /// Why the template was used, if it was.
    public var note: String?

    /// `<p>paragraph</p> <ul>…</ul>`, ready for the feed.
    public var html: String { EpisodeSummaryHTML.compose(paragraph: paragraph, chapterList: chapterList) }
}

public enum EpisodeSummaryDrafter {
    /// A bracketed placeholder for each host, or a shared one when there are no names.
    public static func hostsPlaceholder(_ hosts: [String]) -> String {
        hosts.isEmpty ? "[what the hosts are up to]." : series(hosts.map { "\($0) [what \($0) is up to]" }) + "."
    }

    /// Whether the text still has a hosts placeholder ("[what … up to]") in it.
    public static func hasPlaceholder(_ text: String) -> Bool {
        text.range(of: #"\[what [^\]]+ up to\]"#, options: .regularExpression) != nil
    }

    /// The model's words for the paragraph (without the hosts' line) must number this many.
    public static let wordRange = 15...80

    /// One request to the language model.
    public struct Request: Sendable, Equatable {
        public var instructions: String
        public var prompt: String
        /// nil: greedy (the same answer each time); otherwise sampled with this seed (Regenerate).
        public var seed: UInt64?
    }

    /// Answers a request with plain text.
    public typealias Generate = @Sendable (Request) async throws -> String

    /// Draft the paragraph: the model (retried once with what was wrong), else the template.
    /// It opens with the hosts' line, drafted on its own from `intro` (`EpisodeSummaryInputs.introText`) and the hosts' note.
    /// `generate` nil: the template only.
    public static func draft(_ inputs: EpisodeSummaryInputs, intro: String? = nil, generate: Generate?,
                             seed: UInt64? = nil) async -> EpisodeSummaryDraft {
        let list = EpisodeSummaryHTML.chapterList(inputs.chapters)
        var hostsLine: String?
        if let generate { hostsLine = await self.hostsLine(inputs, intro: intro, generate: generate, seed: seed) }
        // the topics are asked for without the hosts, whose line is separate
        var inputs = inputs
        inputs.hostsNote = nil
        var attempts: [EpisodeSummaryDraft.Attempt] = []
        var note: String?
        if let generate, !inputs.topics.isEmpty {
            var prompt = self.prompt(inputs)
            for attempt in 0..<2 {
                do {
                    let request = Request(instructions: instructions(inputs), prompt: prompt,
                                          seed: seed.map { $0 &+ UInt64(attempt) })
                    let answer = clean(try await ChapterTitleModelGate.shared.withSession { try await generate(request) })
                    let problems = check(answer, inputs: inputs)
                    attempts.append(.init(text: answer, problems: problems))
                    // a topic left out is worth a retry; after it, one in four may be missing
                    // (a topic's words aren't always its title's)
                    let missing = EpisodeSummaryGrounding.coverage(answer, topics: inputs.topics).filter { !$0 }.count
                    if problems.allSatisfy({ $0.hasPrefix(leavesOut) }),
                       missing == 0 || (attempt > 0 && missing <= max(1, inputs.topics.count / 4)) {
                        let paragraph = (hostsLine ?? hostsPlaceholder(inputs.hosts)) + " " + answer
                        return EpisodeSummaryDraft(paragraph: paragraph, chapterList: list, source: .model, attempts: attempts,
                                                   hasHostsPlaceholder: hostsLine == nil, note: nil)
                    }
                    // a fresh start (the last answer anchors the model) told what went wrong
                    prompt = self.prompt(inputs) + "\n\nA first draft went wrong: " + problems.joined(separator: "; ")
                        + ". Don't repeat that: use only the topics above and their own names."
                } catch {
                    note = error.localizedDescription
                    break
                }
            }
            if note == nil { note = "the model's drafts didn't pass the checks" }
        } else if inputs.topics.isEmpty {
            note = "no chapters after the intro"
        } else {
            note = "no language model"
        }
        return EpisodeSummaryDraft(paragraph: template(inputs, hostsLine: hostsLine), chapterList: list, source: .template,
                                   attempts: attempts, hasHostsPlaceholder: hostsLine == nil, note: note)
    }

    /// The hosts' line must number this many words.
    static let hostsLineRange = 3...40

    /// One sentence on what the hosts are up to, from the intro and the hosts' note only
    /// (nil: neither has text, the model failed, or its answer doesn't pass the checks).
    static func hostsLine(_ inputs: EpisodeSummaryInputs, intro: String?, generate: Generate, seed: UInt64?) async -> String? {
        let sources = [intro, inputs.hostsNote].compactMap { $0 }.filter { !$0.isEmpty }
        guard !sources.isEmpty else { return nil }
        let named = inputs.hosts.filter { EpisodeSummaryGrounding.mentionsHosts(sources.joined(separator: " "), hosts: [$0]) }
        let instructions = """
            You write one line of a podcast's episode description: what \(names(named)) are up to outside the show. \
            Write one short sentence of 8 to 25 words, casual and wry, in the third person and the present tense. \
            Use only facts and names given in the text; don't add any. Leave out the topics the episode goes on to cover. \
            If the text doesn't say what they are up to, answer only: None. Plain text only: no heading, list, links, \
            markdown or quotes around the answer.
            """
        var lines: [String] = []
        if let intro, !intro.isEmpty { lines.append("Said in the intro: \"\(intro)\"") }
        if let h = inputs.hostsNote, !h.isEmpty { lines.append("The hosts' note: \(h)") }
        lines.append("\nWrite the sentence.")
        guard let answer = try? await generate(Request(instructions: instructions, prompt: lines.joined(separator: "\n"), seed: seed))
        else { return nil }
        let line = clean(answer)
        guard hostsLineRange.contains(EpisodeSummaryGrounding.wordCount(line)),
              EpisodeSummaryGrounding.ungrounded(line, sources: sources).isEmpty, let last = line.last else { return nil }
        return ".!?".contains(last) ? line : line + "."
    }

    static let leavesOut = "it leaves out "

    /// What's wrong with a model answer (empty: use it). Only a topic left out is
    /// tolerated, on the retry (the topic's words may not be its title's).
    public static func check(_ answer: String, inputs: EpisodeSummaryInputs) -> [String] {
        var problems: [String] = []
        let words = EpisodeSummaryGrounding.wordCount(answer)
        if !wordRange.contains(words) { problems.append(words < wordRange.lowerBound ? "too short (\(words) words)" : "too long (\(words) words; aim for 35 to 60)") }
        if EpisodeSummaryGrounding.repeatsItself(answer) { problems.append("it repeats itself") }
        let covered = EpisodeSummaryGrounding.coverage(answer, topics: inputs.topics)
        let left = zip(inputs.topics, covered).filter { !$1 }.map { "\"\($0.0.chapterTitle)\"" }
        if !left.isEmpty { problems.append(leavesOut + left.joined(separator: ", ")) }
        if inputs.hostsNote == nil, EpisodeSummaryGrounding.mentionsHosts(answer, hosts: inputs.hosts) {
            problems.append("it mentions \(series(inputs.hosts, "or")); leave the hosts out")
        }
        let missing = EpisodeSummaryGrounding.ungrounded(answer, sources: inputs.sourceTexts + (inputs.hostsNote == nil ? [] : inputs.hosts))
        if !missing.isEmpty {
            problems.append("these names aren't in the topic information: " + missing.map { "\"\($0)\"" }.joined(separator: ", "))
        }
        return problems
    }

    /// The fallback paragraph: the hosts' line (nil: a placeholder), then the chapter titles (security, then "For fun").
    public static func template(_ inputs: EpisodeSummaryInputs, hostsLine: String? = nil) -> String {
        let main = inputs.topics.filter { !$0.forFun }.map { $0.proseTitle ?? $0.chapterTitle }.filter { !$0.isEmpty }
        let fun = inputs.topics.filter(\.forFun).map { $0.proseTitle ?? $0.chapterTitle }.filter { !$0.isEmpty }
        var parts = [hostsLine ?? hostsPlaceholder(inputs.hosts)]
        if !main.isEmpty { parts.append("This week: \(series(main)).") }
        if !fun.isEmpty { parts.append("For fun: \(series(fun)).") }
        return parts.joined(separator: " ")
    }

    static func series(_ items: [String], _ conjunction: String = "and") -> String {
        items.count <= 1 ? (items.first ?? "") : items.dropLast().joined(separator: ", ") + " \(conjunction) " + items.last!
    }

    /// The hosts as a series, or "the hosts" with none.
    static func names(_ hosts: [String]) -> String { hosts.isEmpty ? "the hosts" : series(hosts) }

    /// The model's answer as one plain paragraph.
    public static func clean(_ answer: String) -> String {
        var s = answer.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "#", with: "")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        s = s.replacingOccurrences(of: #"^(?:paragraph|description|summary|episode description)\s*:\s*"#, with: "",
                                   options: [.regularExpression, .caseInsensitive])
        if s.count > 1, let f = s.first, let l = s.last, (f == "\"" && l == "\"") || (f == "\u{201C}" && l == "\u{201D}") {
            s = String(s.dropFirst().dropLast())
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    public static func instructions(_ inputs: EpisodeSummaryInputs) -> String {
        let hostedBy = inputs.hosts.isEmpty ? "" : " hosted by " + series(inputs.hosts)
        var s = """
            You write the episode description for a casual tech and security podcast\(hostedBy). \
            Write one short paragraph of 2 to 4 sentences, 35 to 60 words in all, in the show's style: casual and wry, \
            with the odd aside, question mark or parenthetical. Give each topic one short clause, in order: the security \
            topics first, then the topics marked "for fun" together in the last sentence, which starts "For fun". \
            Name each topic by its subject (a company, product or thing from its information). Mention every topic, and only the listed \
            topics. Use only facts and names (people, companies, products, places, numbers) given in the topic information; \
            don't add any. Don't use the chapter titles' wordplay as facts. Plain text only: no heading, list, links, \
            markdown or quotes around the answer.
            """
        if inputs.hostsNote == nil {
            s += " Don't mention \(series(inputs.hosts + ["the hosts"], "or")): their line is added separately."
        } else {
            s += " Open with one short sentence about what \(names(inputs.hosts)) are up to, using only what the hosts' note says."
        }
        if !inputs.examples.isEmpty {
            s += "\n\nExamples of the style from other episodes. They show the style only: never use their topics, names or facts.\n" + inputs.examples.map { "- " + $0 }.joined(separator: "\n")
        }
        return s
    }

    public static func prompt(_ inputs: EpisodeSummaryInputs) -> String {
        var lines: [String] = []
        if let h = inputs.hostsNote { lines.append("The hosts' note (what \(names(inputs.hosts)) are up to): \(h)\n") }
        lines.append("Topics in this episode, in order:")
        for (i, t) in inputs.topics.enumerated() {
            lines.append("\(i + 1). Chapter title: \(t.chapterTitle)" + (t.forFun ? " (for fun)" : ""))
            if let h = t.notesHeading, h != t.chapterTitle { lines.append("   Notes: \(h)" + (t.notesBody.map { " — \($0)" } ?? "")) }
            if let a = t.articleTitle { lines.append("   Article: \(a)" + (t.articleDescription.map { " — \($0)" } ?? "")) }
            if let said = t.said { lines.append("   Said on the show: \"\(said)\"") }
        }
        lines.append("\nWrite the paragraph.")
        return lines.joined(separator: "\n")
    }
}

/// The on-device model for `EpisodeSummaryDrafter` (Foundation Models).
@available(macOS 26.0, iOS 26.0, *)
public enum EpisodeSummaryLanguageModel {
    public enum Failure: Error, LocalizedError {
        case unavailable(String)
        public var errorDescription: String? {
            switch self { case .unavailable(let why): "On-device model unavailable (\(why))" }
        }
    }

    /// Security news trips the default guardrails; this only rewrites the given topic text,
    /// so the permissive content-transformation guardrails apply (plain-text answers).
    public static let generate: EpisodeSummaryDrafter.Generate = { request in
        let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
        guard case .available = model.availability else { throw Failure.unavailable("\(model.availability)") }
        let session = LanguageModelSession(model: model, instructions: request.instructions)
        let sampling: GenerationOptions.SamplingMode = request.seed.map { .random(probabilityThreshold: 0.9, seed: $0) } ?? .greedy
        let response = try await session.respond(to: request.prompt,
                                                 options: GenerationOptions(samplingMode: sampling, temperature: request.seed == nil ? nil : 0.8,
                                                                            maximumResponseTokens: 260))
        return response.content
    }
}

// MARK: - Labels

/// Suggested summaries and what was kept, per episode audio (by SHA-256), in
/// Application Support/AutoEdit/SummaryLabels: each draft with its inputs, whether it was
/// used or copied, the summary after the user's edits and the one saved into the file.
///
/// `outcome`: "shown" (never used), "used" (saved as drafted), "used_edited", "copied",
/// "not_used" (a different summary was saved).
public struct EpisodeSummaryLabelLog: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var id: UUID
        public var time: Date
        public var updated: Date
        public var inputs: EpisodeSummaryInputs
        public var draft: EpisodeSummaryDraft
        public var draftHTML: String
        public var summaryBefore: String
        public var used: Bool
        public var copied: Bool
        /// The summary field after Use (and any edits).
        public var finalSummary: String?
        /// The summary in the file when it was saved after this draft.
        public var savedSummary: String?
        public var saved: Date?
        public var outcome: String
    }

    public var format = "autoedit-summary-labels"
    public var formatVersion = 1
    public var app: String
    public var audioSHA256: String
    public var audioName: String
    public var entries: [Entry] = []

    public init(app: String, audioSHA256: String, audioName: String) {
        self.app = app; self.audioSHA256 = audioSHA256; self.audioName = audioName
    }

    @discardableResult
    public mutating func shown(_ draft: EpisodeSummaryDraft, inputs: EpisodeSummaryInputs, summaryBefore: String, now: Date = Date()) -> UUID {
        let e = Entry(id: UUID(), time: now, updated: now, inputs: inputs, draft: draft, draftHTML: draft.html, summaryBefore: summaryBefore,
                      used: false, copied: false, finalSummary: nil, savedSummary: nil, saved: nil, outcome: "shown")
        entries.append(e)
        return e.id
    }

    public mutating func used(_ id: UUID, summary: String, now: Date = Date()) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].used = true
        entries[i].finalSummary = summary
        entries[i].updated = now
        entries[i].outcome = outcome(entries[i])
    }

    public mutating func copied(_ id: UUID, now: Date = Date()) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].copied = true
        entries[i].updated = now
        entries[i].outcome = outcome(entries[i])
    }

    /// The summary field changed: recorded with the last used draft.
    public mutating func summaryChanged(to summary: String, now: Date = Date()) {
        guard let i = entries.lastIndex(where: \.used), entries[i].finalSummary != summary else { return }
        entries[i].finalSummary = summary
        entries[i].updated = now
        entries[i].outcome = outcome(entries[i])
    }

    /// The file was saved with `summary`: recorded with the latest draft.
    public mutating func saved(summary: String, now: Date = Date()) {
        guard let i = entries.indices.last else { return }
        entries[i].savedSummary = summary
        entries[i].saved = now
        entries[i].updated = now
        entries[i].outcome = outcome(entries[i])
    }

    func outcome(_ e: Entry) -> String {
        let final = e.savedSummary ?? e.finalSummary
        if e.used, let final {
            return EpisodeSummaryHTML.normalized(final) == EpisodeSummaryHTML.normalized(e.draftHTML) ? "used" : "used_edited"
        }
        if e.savedSummary != nil { return e.copied ? "copied" : "not_used" }
        return e.copied ? "copied" : "shown"
    }

    public static func fileName(audioSHA256: String) -> String { "summary-\(audioSHA256.prefix(16)).json" }

    public static func load(app: String, audioSHA256: String, audioName: String, in directory: URL) -> EpisodeSummaryLabelLog {
        let url = directory.appendingPathComponent(fileName(audioSHA256: audioSHA256))
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: url), let log = try? d.decode(EpisodeSummaryLabelLog.self, from: data), log.audioSHA256 == audioSHA256 {
            return log
        }
        return EpisodeSummaryLabelLog(app: app, audioSHA256: audioSHA256, audioName: audioName)
    }

    public func save(in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(self).write(to: directory.appendingPathComponent(Self.fileName(audioSHA256: audioSHA256)), options: .atomic)
    }
}
