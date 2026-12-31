import Foundation
import FoundationModels
import NaturalLanguage

/// A linked article's page as far as chapter titles care: its title and description
/// (`og:` tags, then `twitter:`, then `<title>` / `<meta name="description">`).
public struct ArticlePage: Sendable, Equatable {
    public var title: String?
    public var description: String?

    public init(title: String?, description: String? = nil) { self.title = title; self.description = description }

    /// Title and description from a page's HTML (entities decoded, whitespace collapsed;
    /// the title is not cleaned).
    public init(html: String) {
        func meta(_ key: String) -> String? {
            // <meta property="og:title" content="…"> in either attribute order
            let k = NSRegularExpression.escapedPattern(for: key)
            for pattern in [#"<meta[^>]+(?:property|name)\s*=\s*["']"# + k + #"["'][^>]*content\s*=\s*"([^"]*)""#,
                            #"<meta[^>]+(?:property|name)\s*=\s*["']"# + k + #"["'][^>]*content\s*=\s*'([^']*)'"#,
                            #"<meta[^>]+content\s*=\s*"([^"]*)"[^>]*(?:property|name)\s*=\s*["']"# + k + #"["']"#] {
                if let v = Self.firstGroup(pattern, in: html) { return v }
            }
            return nil
        }
        func tidy(_ s: String?) -> String? {
            guard let s else { return nil }
            let t = Self.decodeEntities(s).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            return t.isEmpty ? nil : t
        }
        title = tidy(meta("og:title") ?? meta("twitter:title") ?? Self.firstGroup(#"<title[^>]*>([\s\S]*?)</title>"#, in: html))
        description = tidy(meta("og:description") ?? meta("twitter:description") ?? meta("description"))
    }

    static func firstGroup(_ pattern: String, in s: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    public static func decodeEntities(_ s: String) -> String {
        var t = s
        let named = ["&quot;": "\"", "&#39;": "'", "&apos;": "'", "&lt;": "<", "&gt;": ">", "&nbsp;": " ",
                     "&rsquo;": "\u{2019}", "&lsquo;": "\u{2018}", "&ldquo;": "\u{201C}", "&rdquo;": "\u{201D}",
                     "&mdash;": "\u{2014}", "&ndash;": "\u{2013}", "&hellip;": "\u{2026}"]
        for (k, v) in named { t = t.replacingOccurrences(of: k, with: v) }
        if let re = try? NSRegularExpression(pattern: #"&#(x?)([0-9a-fA-F]+);"#) {
            for m in re.matches(in: t, range: NSRange(t.startIndex..., in: t)).reversed() {
                guard let all = Range(m.range, in: t), let hex = Range(m.range(at: 1), in: t), let num = Range(m.range(at: 2), in: t),
                      let code = UInt32(t[num], radix: t[hex].isEmpty ? 10 : 16), let scalar = Unicode.Scalar(code) else { continue }
                t.replaceSubrange(all, with: String(Character(scalar)))
            }
        }
        return t.replacingOccurrences(of: "&amp;", with: "&")   // last, so "&amp;quot;" stays "&quot;"
    }
}

/// Short chapter titles from linked articles' page titles.
///
/// 1. `clean`: dates, "BREAKING:"-style prefixes, the site name, CVE lists and trailing
///    punctuation removed.
/// 2. A cleaned title of at most `shortEnough` words is used as it is.
/// 3. Otherwise `ruleShorten` keeps an ordered subsequence of the title's words (about 3).
///    With `useModel`, the on-device language model summarises it in 2–4 words from the
///    title and the page description first; the summary must be grounded (every content
///    word in the title or description), and the rules are the fallback when the model is
///    unavailable, refuses or isn't grounded.
///
/// Against the show's published chapter titles for 91 linked articles (episodes 440–464),
/// the rules and the model score the same (content-word F1 0.299 each; exact 6 vs 5),
/// so the rules, instant and deterministic, are the default.
public enum ArticleTitleShortener {
    /// Cleaned titles up to this many words are used as they are. The show's published
    /// chapter titles have a median of 3 words (2: 34%, 3: 33%, 4: 15%).
    public static let shortEnough = 3
    /// Words the summary and the rule shortener aim for.
    public static let target = 3
    /// Whether `shorten` asks the on-device model by default (see the type's notes).
    /// On: on real episode notes the rules alone gave fragments ("Update security 1Password's",
    /// "nearby phone trailer") where the grounded model summary read well. Rules stay the fallback.
    public static let usesModelByDefault = true

    public enum Source: String, Codable, Sendable { case asIs = "as-is", model, rule }

    public struct Result: Sendable, Equatable {
        /// The short title.
        public var text: String
        /// The cleaned full title.
        public var full: String
        public var source: Source
        /// Why the model's answer wasn't used, if it was tried.
        public var note: String?
    }

    /// Short title for an article. Without `useModel` (or without the model) the rules only.
    public static func shorten(title: String, description: String? = nil, host: String? = nil,
                               useModel: Bool = usesModelByDefault, shortEnough: Int = shortEnough) async -> Result {
        let full = clean(title, host: host)
        if wordCount(full) <= shortEnough { return Result(text: full, full: full, source: .asIs) }
        var note: String?
        if useModel {
            if #available(macOS 26.0, iOS 26.0, *) {
                do {
                    let r = try await ArticleTitleSummarizer.summarize(title: full, description: description) {
                        acceptSummary($0, title: full, description: description)
                    }
                    if let ok = r.accepted { return Result(text: ok, full: full, source: .model) }
                    note = "summary not grounded: \(r.answers.joined(separator: " / "))"
                } catch {
                    note = error.localizedDescription
                }
            } else {
                note = "language model needs macOS 26"
            }
        }
        return Result(text: ruleShorten(full), full: full, source: .rule, note: note)
    }

    /// The rules-only short title (no model): `clean`, then `ruleShorten` when it's long.
    public static func shortenByRules(_ title: String, host: String? = nil, shortEnough: Int = shortEnough) -> String {
        let full = clean(title, host: host)
        return wordCount(full) <= shortEnough ? full : ruleShorten(full)
    }

    /// A model's summary tidied and checked: filler words ("Backend", "New", "the") dropped,
    /// at most 4 words (longer ones shortened by the rules), every content word grounded.
    public static func acceptSummary(_ summary: String, title: String, description: String?) -> String? {
        var s = clean(summary.trimmingCharacters(in: CharacterSet(charactersIn: "\"'\u{201C}\u{201D}\u{2018}\u{2019} ")))
        let words = s.split(separator: " ").map(String.init)
        let kept = words.enumerated().filter { i, w in
            let k = w.lowercased()
            return !(articles.contains(k) || modifiers.contains(k)) || isName(w, first: i == 0)
        }.map(\.element)
        if kept.count >= 2 && kept.count < words.count { s = kept.joined(separator: " ") }
        if wordCount(s) > 4 { s = ruleShorten(s) }
        let n = wordCount(s)
        guard (1...4).contains(n), isGrounded(s, in: [title, description ?? ""]) else { return nil }
        return s
    }

    // MARK: Cleanup

    static let month = #"\b(?:Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|June?|July?|Aug(?:ust)?|Sep(?:t(?:ember)?)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\b\.?"#
    static let weekday = #"(?:(?:Mon|Tues?|Wed(?:nes)?|Thu(?:rs?)?|Fri|Sat(?:ur)?|Sun)(?:day)?\.?,?\s+)"#
    static let day = #"(?:[0-3]?\d)(?:st|nd|rd|th)?(?:\s*[-\u2013]\s*[0-3]?\d(?:st|nd|rd|th)?)?"#
    static let year = #"(?:19|20)\d\d"#
    /// A date with a year (or a numeric day/month): "Nov 25, 2026", "25 November 2026",
    /// "November 2026", "2026-11-25", "11/25/2026", "11/25", "25.11.2026".
    static let fullDate = "(?:" + weekday + "?(?:"
        + month + #"\s+"# + day + #"(?:,?\s+"# + year + ")?"   // Nov 25(, 2026)
        + "|" + day + #"\s+"# + month + #",?\s+"# + year        // 25 Nov 2026
        + "|" + month + #",?\s+"# + year                         // November 2026
        + "|" + year + #"[-/.][01]?\d[-/.][0-3]?\d"#             // 2026-11-25
        + "|" + #"[01]?\d/[0-3]?\d(?:/(?:"# + year + #"|\d\d))?"#  // 11/25(/2026)
        + "|" + #"[0-3]?\d\.[01]?\d\.\#(year)"#                  // 25.11.2026
        + "))"
    static let updated = #"(?:(?:last\s+)?updated?|published|posted|revised|as\s+of)"#
    static let dash = #"[-–—|:,·•]"#

    static let prefixes = ["BREAKING NEWS", "BREAKING", "Breaking", "Exclusive", "EXCLUSIVE", "UPDATE", "Update", "UPDATED", "Updated",
                           "JUST IN", "Just In", "WATCH", "Watch", "VIDEO", "Video", "LIVE", "Live", "Opinion", "OPINION",
                           "Analysis", "Explainer", "Op-Ed", "Editorial", "Podcast", "Press Release", "PRESS RELEASE",
                           "Sponsored", "Alert", "ALERT", "Developing", "DEVELOPING", "Report", "News", "NEWS", "Scoop"]

    /// The title without dates, news-desk prefixes, the site name, CVE lists and trailing
    /// punctuation. Never empties a title: a step that would is skipped.
    public static func clean(_ title: String, host: String? = nil) -> String {
        var t = collapse(title)
        func apply(_ pattern: String, _ with: String = " ", options: NSRegularExpression.Options = [.caseInsensitive]) {
            guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return }
            let r = collapse(re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: with))
            if r.contains(where: \.isLetter) || r.contains(where: \.isNumber) && !t.contains(where: \.isLetter) { t = r }
        }
        for _ in 0..<3 {   // the steps uncover each other ("Title (Nov 25) | Site")
            let before = t
            // bracketed dates and update notes: "(Nov 25, 2026)", "[Updated 11/25]", "(2026)", "(Updated)"
            apply(#"[\(\[]\s*(?:"# + updated + #"\s*:?\s*)?(?:"# + fullDate + "|" + year + #")?\s*[\)\]]"#)
            apply(#"[\(\[]\s*"# + updated + #"\b[^\)\]]*[\)\]]"#)
            // bracketed tags: "[Video]", "(Exclusive)"
            apply(#"[\(\[]\s*(?:video|audio|podcast|pdf|exclusive|breaking|watch|live|updated?|paywall|sponsored|opinion)\s*[\)\]]"#)
            // trailing: "– November 25, 2026", ", updated Nov 25", "on Monday, Nov 25"
            apply(#"\s*(?:"# + dash + #"\s*)?(?:"# + updated + #"\s*:?\s*)?(?:(?:on|for|from|of|in)\s+)?"# + fullDate + #"\s*$"#, "")
            apply(#"\s*"# + dash + #"\s*"# + updated + #"\s*:?\s*$"#, "")
            // leading: "Nov 25, 2026 – ", "Updated: ", "2026-11-25: "
            apply(#"^\s*(?:"# + updated + #"\s*:?\s*)?"# + fullDate + #"\s*"# + dash + #"\s*"#, "")
            apply(#"^\s*"# + updated + #"\s*:\s*"#, "")
            // a full date with a year anywhere else: "Patch Tuesday, November 2026 Edition"
            apply(#"(?:,\s*)?\b(?:"# + month + #"\s+"# + day + #",?\s+"# + year + "|" + month + #",?\s+"# + year
                  + "|" + year + #"-[01]\d-[0-3]\d)\b"#)
            // a trailing attribution: "…: report", "…, study finds"
            apply(#"\s*(?::|,|\u2013|\u2014|-)\s*(?:(?:new\s+)?(?:report|study|survey|poll|sources?)(?:\s+(?:says|finds|shows|claims))?|(?:study|report|researchers?|scientists|experts|company)\s+(?:says|finds|say|find|claims?|shows))\s*$"#, "")
            // news-desk prefixes: "BREAKING:", "Exclusive –"
            let p = prefixes.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
            apply(#"^\s*(?:"# + p + #")\s*(?::|–|—|-|\|)\s*"#, "", options: [])
            // CVE lists, when other words remain: "(CVE-2026-1234, CVE-2026-5678)"
            let cve = #"CVE-\d{4}-\d{4,}"#
            apply(#"[\(\[]?\s*"# + cve + #"(?:\s*(?:,|and|&|/)\s*"# + cve + #")*\s*[\)\]]?"#)
            t = dropSite(t, host: host)
            t = trimPunctuation(t)
            if t == before { break }
        }
        return t
    }

    /// "Title | Site", "Title - Site", "Site | Title" (when the site matches the host).
    static func dropSite(_ title: String, host: String?) -> String {
        var t = title
        let hostKey = host.map(letters(ofHost:)) ?? ""
        func isHost(_ s: String) -> Bool {   // "Krebs on Security", "NASA Science" for nasa.gov
            let l = letters(s)
            return hostKey.count >= 3 && wordCount(s) <= 4 && l.contains(hostKey) && l.count <= hostKey.count + 16
        }
        // "Site | Title" first, so the title isn't taken for a site name
        for sep in [" | ", " - ", " — ", " – ", ": "] {
            guard let r = t.range(of: sep) else { continue }
            if isHost(String(t[..<r.lowerBound])), wordCount(String(t[r.upperBound...])) >= 1 { t = String(t[r.upperBound...]) }
        }
        for sep in [" | ", " - ", " — ", " – ", " :: ", " · ", " • "] {
            guard let r = t.range(of: sep, options: .backwards) else { continue }
            let site = String(t[r.upperBound...]), head = String(t[..<r.lowerBound])
            if (wordCount(site) <= 3 && wordCount(head) >= 3) || (isHost(site) && wordCount(head) >= 1) { t = head }
        }
        return t
    }

    static func letters(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }

    /// "www.bleepingcomputer.com" -> "bleepingcomputer"
    static func letters(ofHost host: String) -> String {
        var parts = host.lowercased().split(separator: ".").map(String.init)
        if parts.first == "www" || parts.first == "m" || parts.first == "en" { parts.removeFirst() }
        if parts.count >= 2 { parts.removeLast() }                       // .com
        if parts.count >= 2, ["co", "com", "org", "ac", "gov"].contains(parts.last!) { parts.removeLast() }   // .co.uk
        return letters(parts.last ?? "")
    }

    static func collapse(_ s: String) -> String {
        s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+([,;:.!?\)\]])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"([\(\[])\s+"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\(\s*\)|\[\s*\]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #",\s*,"#, with: ",", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    static func trimPunctuation(_ s: String) -> String {
        var t = s
        let trailing = CharacterSet(charactersIn: " .,;:!?\u{2026}|-\u{2013}\u{2014}·•/")
        let leading = CharacterSet(charactersIn: " ,;:|-\u{2013}\u{2014}·•/")
        while let c = t.unicodeScalars.last, trailing.contains(c) { t.unicodeScalars.removeLast() }
        while let c = t.unicodeScalars.first, leading.contains(c) { t.unicodeScalars.removeFirst() }
        // unbalanced quotes or brackets left at either end
        for (open, close) in [("\"", "\""), ("\u{201C}", "\u{201D}"), ("(", ")"), ("[", "]")] {
            if t.hasPrefix(open) && t.hasSuffix(close) && t.count > 2 && t.dropFirst().dropLast().contains(open) == false {
                t = String(t.dropFirst().dropLast())
            }
            if t.hasSuffix(open) && open != close { t.removeLast() }
        }
        return t.trimmingCharacters(in: .whitespaces)
    }

    public static func wordCount(_ s: String) -> Int { s.split(whereSeparator: { $0 == " " }).filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }.count }

    /// The head of "Head: rest of the headline" when the head is a complete short title
    /// (2–4 words, not ending on a function word) and the rest is longer.
    public static func headBeforeColon(_ title: String) -> String? {
        guard let r = title.range(of: ": "), title[r.upperBound...].range(of: ": ") == nil else { return nil }
        let head = String(title[..<r.lowerBound]), tail = String(title[r.upperBound...])
        let n = wordCount(head)
        guard (2...shortEnough).contains(n), wordCount(tail) >= 3,
              let last = head.split(separator: " ").last.map({ $0.lowercased() }),
              !stopwords.contains(last), !breaks.contains(last), !last.hasSuffix("'s") else { return nil }
        return head
    }

    // MARK: Rule shortener

    static let articles: Set<String> = ["a", "an", "the"]
    /// Words that rarely carry a chapter title: intensifiers, hedges and generic adjectives.
    static let modifiers: Set<String> = [
        "backend", "back-end", "frontend", "new", "major", "massive", "huge", "big", "critical", "serious", "severe",
        "latest", "recent", "ongoing", "alleged", "allegedly", "reported", "reportedly", "possible", "potential",
        "potentially", "significant", "widespread", "global", "several", "multiple", "many", "some", "various",
        "more", "most", "very", "just", "now", "again", "still", "finally", "officially", "actually", "really",
        "here's", "here’s", "how", "why", "what", "when", "this", "that", "these", "those", "its", "it's", "their",
        "his", "her", "our", "your", "my", "first-ever", "ever", "largest", "biggest", "top", "key", "important",
        "popular", "widely-used", "widely", "used", "high-severity", "actively", "exploited", "unprecedented",
        "dangerous", "sophisticated", "advanced", "notorious", "infamous", "mysterious", "strange", "weird", "bizarre",
        "shocking", "surprising", "incredible", "amazing", "stunning", "officials", "experts", "researchers", "say", "says",
        "said", "warn", "warns", "report", "reports", "according", "could", "may", "might", "will", "would", "can",
        "should", "is", "are", "was", "were", "be", "been", "being", "has", "have", "had", "do", "does", "did",
        "scientists", "researchers", "experts", "study", "finds", "find", "found", "discover", "discovers", "discovered",
        "reveal", "reveals", "revealed", "revealing", "entire", "spectacular", "serendipitous", "stunned", "thought",
        "claims", "claim", "making", "makes", "make", "using", "uses", "get", "gets", "getting", "thanks", "inside",
        "hidden", "secret", "secrets", "everything", "need", "know", "you", "we", "it", "they", "them", "so", "far",
        "genetically", "officially", "active", "exploitable", "single", "own", "other", "another", "one", "two",
    ]
    /// Words that end the leading phrase (the head before them carries the title).
    static let breaks: Set<String> = [
        "for", "with", "from", "after", "in", "on", "to", "as", "and", "but", "that", "which", "who", "via", "by",
        "amid", "over", "into", "while", "because", "since", "despite", "against", "at", "about", "than", "of", "&",
        "or", "if", "until", "before", "during", "through", "without", "under", "toward", "towards", "across",
    ]

    /// An ordered subsequence of the title's words, about `target` long: articles and
    /// modifiers ("Backend", "New", "Major") dropped, the leading phrase (up to a
    /// preposition or conjunction) kept, proper nouns and product names preferred.
    public static func ruleShorten(_ title: String, target: Int = target) -> String {
        guard wordCount(title) > target else { return title }
        // the first part before a sentence end or a separator, when it has two words or more
        // ("Artemis II: NASA's First Crewed Lunar Flyby" -> "Artemis II")
        if let re = try? NSRegularExpression(pattern: #"(?:[.!?;]|:)\s+|\s+[|\u2013\u2014-]\s+"#),
           let m = re.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
           let r = Range(m.range, in: title) {
            let head = trimPunctuation(String(title[..<r.lowerBound]))
            let content = tokens(head).filter { !articles.contains($0.lowercased()) && !modifiers.contains($0.lowercased()) }
            if content.count >= 2 { return ruleShorten(head, target: target) }
        }
        let words = title.split(separator: " ").map(String.init)
        let tags = lexicalTags(title)
        func key(_ w: String) -> String { w.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        // the clause before a ": " that ends a short head is the subject ("Operation X: ...")
        var kept: [(i: Int, w: String)] = []
        for (i, w) in words.enumerated() {
            let k = key(w)
            if k.isEmpty { continue }
            if articles.contains(k) { continue }
            if modifiers.contains(k) && !isName(w, first: i == 0) { continue }
            kept.append((i, w.trimmingCharacters(in: CharacterSet(charactersIn: ",;:\"\u{201C}\u{201D}"))))
        }
        if kept.isEmpty { return title }
        // the leading phrase: up to the first break word after at least two kept words
        var lead: [(i: Int, w: String)] = []
        for item in kept {
            if lead.count >= 2 && breaks.contains(key(item.w)) { break }
            if breaks.contains(key(item.w)) { continue }
            lead.append(item)
            if words[item.i].hasSuffix(":") || words[item.i].hasSuffix(",") , lead.count >= 2 { break }
        }
        if lead.count < 2 { lead = kept.filter { !breaks.contains(key($0.w)) } }
        // too long: drop the weakest words (adverbs, adjectives, then verbs; later before earlier)
        func weight(_ item: (i: Int, w: String)) -> Int {
            if isName(item.w, first: item.i == 0) { return 6 }
            let first = item.i == lead.first?.i ? 2 : 0   // the subject usually leads
            switch tags[item.i] {
            case .noun?: return 4 + first
            case .verb?: return 2 + first
            case .adjective?, .number?: return 1 + first
            default: return first
            }
        }
        while lead.count > target {
            let drop = lead.indices.min { a, b in
                let wa = weight(lead[a]), wb = weight(lead[b])
                return wa != wb ? wa < wb : a > b
            }!
            lead.remove(at: drop)
        }
        let out = trimPunctuation(lead.map(\.w).joined(separator: " "))
        return out.isEmpty ? title : out
    }

    /// A proper noun or product name: internal capitals or digits ("1Password", "iOS"),
    /// all caps ("AWS"), or capitalised in a sentence-case title.
    static func isName(_ w: String, first: Bool) -> Bool {
        let letters = w.filter(\.isLetter)
        guard !letters.isEmpty else { return w.contains(where: \.isNumber) }
        if w.dropFirst().contains(where: \.isUppercase) { return true }
        if w.contains(where: \.isNumber) { return true }
        if letters.count >= 2 && letters.allSatisfy(\.isUppercase) { return true }
        return false
    }

    /// Lexical class of each space-separated word (first tag inside it).
    static func lexicalTags(_ title: String) -> [NLTag?] {
        let words = title.split(separator: " ", omittingEmptySubsequences: false)
        var starts: [String.Index] = []
        var idx = title.startIndex
        for w in words {
            starts.append(idx)
            idx = title.index(idx, offsetBy: w.count)
            if idx < title.endIndex { idx = title.index(after: idx) }
        }
        var out = [NLTag?](repeating: nil, count: words.count)
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = title
        tagger.enumerateTags(in: title.startIndex..<title.endIndex, unit: .word, scheme: .lexicalClass,
                             options: [.omitWhitespace, .omitPunctuation]) { tag, r in
            if let i = starts.lastIndex(where: { $0 <= r.lowerBound }), out[i] == nil { out[i] = tag }
            return true
        }
        return out.enumerated().filter { !words[$0.offset].isEmpty }.map(\.element)
    }

    // MARK: Grounding

    public static let stopwords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "of", "to", "in", "on", "at", "for", "by", "as", "vs", "with", "from",
        "is", "are", "was", "be", "it", "its", "this", "that", "into", "over", "up", "out", "off", "how", "why", "what",
        "s", "&", "not", "no", "new",
    ]

    /// Every content word of `summary` appears in one of `sources` (case and simple
    /// inflections aside); a brand-like source word ("1Password", "iOS") must be
    /// written exactly as in the source.
    public static func isGrounded(_ summary: String, in sources: [String]) -> Bool {
        tokens(summary).contains { !stopwords.contains($0.lowercased()) } && ungrounded(summary, in: sources).isEmpty
    }

    /// The content words of `summary` that aren't in `sources` (or change a brand name's case).
    public static func ungrounded(_ summary: String, in sources: [String]) -> [String] {
        let source = sources.flatMap(tokens)
        return tokens(summary).filter { w in
            guard !stopwords.contains(w.lowercased()) else { return false }
            let matches = source.filter { sameWord($0, w) }
            return matches.isEmpty || (matches.allSatisfy { isBrand($0) } && !matches.contains(w))
        }
    }

    /// Same word up to case and a simple inflection: "attacks"/"attacked", "delivers"/"delivery",
    /// "exploited"/"exploitation" (stems equal, or sharing at least 5 letters with at most 5 more).
    public static func sameWord(_ a: String, _ b: String) -> Bool {
        let x = a.lowercased(), y = b.lowercased()
        if x == y { return true }
        guard x.contains(where: \.isLetter) else { return false }   // numbers match exactly
        let sx = stem(x), sy = stem(y)
        if sx == sy { return true }
        let common = zip(sx, sy).prefix { $0 == $1 }.count
        return common >= 5 && sx.count - common <= 5 && sy.count - common <= 5
    }

    public static func tokens(_ s: String) -> [String] {
        s.replacingOccurrences(of: "\u{2019}", with: "'")
            .components(separatedBy: CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: "'")))
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .map { $0.hasSuffix("'s") ? String($0.dropLast(2)) : $0 }
            .filter { !$0.isEmpty }
    }

    public static func isBrand(_ w: String) -> Bool {
        w.dropFirst().contains(where: \.isUppercase) && w.contains(where: \.isLowercase) || (w.contains(where: \.isNumber) && w.contains(where: \.isLetter))
    }

    /// Crude English stem: "attacks", "attacked", "attacking" -> "attack".
    static func stem(_ w: String) -> String {
        var s = w
        for suffix in ["ing", "ers", "ies", "ied", "es", "ed", "er", "s"] where s.count > suffix.count + 2 && s.hasSuffix(suffix) {
            s = String(s.dropLast(suffix.count))
            if suffix == "ies" || suffix == "ied" { s += "y" }
            break
        }
        if s.count > 3, let last = s.last, let prev = s.dropLast().last, last == prev, !"aeiouls".contains(last) { s.removeLast() }   // "stopp" -> "stop"
        if s.count > 3 && s.hasSuffix("e") { s.removeLast() }   // "rule"/"rul" -> "rul"
        return s
    }
}

/// Serializes chapter title, article title and episode summary model sessions across editor windows.
public actor ChapterTitleModelGate {
    public static let shared = ChapterTitleModelGate()
    private var busy = false

    public func withSession<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        while busy { try await Task.sleep(for: .milliseconds(20)) }
        try Task.checkCancellation()
        busy = true
        defer { busy = false }
        return try await work()
    }
}

/// Asks the on-device language model for a 2–4 word chapter title for an article.
@available(macOS 26.0, iOS 26.0, *)
public enum ArticleTitleSummarizer {
    /// How a headline becomes a chapter title (made-up headlines, except the first, which is
    /// the host's own example).
    static let examples: [(String, String)] = [
        ("1Password Backend Security Incident", "1Password Security Incident"),
        ("Researchers Discover Critical Flaw in Popular Router Firmware Used by Millions", "Router Firmware Flaw"),
        ("Scientists stunned as telescope spots water vapor on a distant exoplanet", "Exoplanet Water Vapor"),
        ("Police take down massive botnet used by ransomware gangs in global operation", "Ransomware Botnet Takedown"),
        ("Acme Cloud confirms customer data was stolen in support system breach", "Acme Cloud Breach"),
    ]

    public enum Failure: Error, LocalizedError {
        case unavailable(String)
        public var errorDescription: String? {
            switch self { case .unavailable(let why): "On-device model unavailable (\(why))" }
        }
    }

    /// The model's answers (a second try when `accept` turns the first down, told which words
    /// weren't in the article) and the accepted one, if any.
    public static func summarize(title: String, description: String?, attempts: Int = 2,
                                 accept: @escaping @Sendable (String) -> String?) async throws -> (answers: [String], accepted: String?) {
        try await ChapterTitleModelGate.shared.withSession {
            try await summarizeInSession(title: title, description: description, attempts: attempts, accept: accept)
        }
    }

    private static func summarizeInSession(title: String, description: String?, attempts: Int,
                                           accept: (String) -> String?) async throws -> (answers: [String], accepted: String?) {
        // Security news trips the default guardrails ("unsafe content"); this only rewords a
        // headline. The permissive guardrails apply to plain-text answers (not guided generation).
        let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
        guard case .available = model.availability else { throw Failure.unavailable("\(model.availability)") }
        let session = LanguageModelSession(model: model, instructions: """
            You write chapter titles for a casual tech and security podcast. Each chapter covers one news article. \
            A chapter title is a short noun phrase of 2 to 4 words, usually 3: the main subject (a company, \
            product, place or thing) and what happened to it. Take the words from the article's title; use \
            the description only to understand it or for a name the title leaves out. Keep product and company names exactly as written. Leave out dates, the \
            publication's name, and filler words like "new", "major", "backend", "critical", "scientists" or \
            "researchers". Examples:
            \(examples.map { "\($0.0) -> \($0.1)" }.joined(separator: "\n"))
            """)
        var prompt = "Article title: \(title)\n"
        if let description, !description.isEmpty { prompt += "Description: \(description.prefix(400))\n" }
        prompt += "Answer with only the chapter title."
        var answers: [String] = []
        for _ in 0..<max(1, attempts) {
            let response = try await session.respond(to: prompt, options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 24))
            let line = response.content.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let answer = line.replacingOccurrences(of: #"^\s*(?:chapter\s+title\s*:|title\s*:|->)\s*"#, with: "",
                                                   options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: "*", with: "")
            answers.append(answer)
            if let ok = accept(answer) { return (answers, ok) }
            let missing = ArticleTitleShortener.ungrounded(answer, in: [title, description ?? ""])
            prompt = missing.isEmpty
                ? "That is too long. Answer with 2 to 4 words from the article's title."
                : "The article doesn't use the words \(missing.map { "\"\($0)\"" }.joined(separator: ", ")). "
                    + "Answer again with 2 to 4 words taken from the article's title."
        }
        return (answers, nil)
    }
}
