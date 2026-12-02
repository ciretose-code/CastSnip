import Foundation
import NaturalLanguage

/// A proposed chapter start: provisional until the user accepts it.
public struct ChapterSuggestion: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    /// Seconds from the start of the episode audio.
    public var time: Double
    /// Boundary probability (uncalibrated logistic output).
    public var score: Float
    /// Short extractive title (salient words that follow the start); for the user to rename.
    public var title: String
    public init(id: UUID = UUID(), time: Double, score: Float, title: String) {
        self.id = id; self.time = time; self.score = score; self.title = title
    }
}

public struct ChapterSuggester: Sendable {
    public var model: ChapterModel
    public init(model: ChapterModel) { self.model = model }

    static let closing = try! NSRegularExpression(pattern:
        #"(?:that's|that was|that is|there's|there is) my (?:something )?(?:fun|topic|story|article|first one|second one)"#)
    static let saving = try! NSRegularExpression(pattern: #"(?:wait|save).{0,30}(?:fun|topic)|looking forward.{0,30}(?:fun|topic)"#)

    /// Suggest chapter starts (excluding the implicit intro at 0) with provisional titles.
    public func suggest(_ transcript: ChapterTranscript) throws -> [ChapterSuggestion] {
        let features = try ChapterFeatures.analyze(transcript, hashBuckets: model.hashBuckets)
        return suggest(features)
    }

    public func suggest(_ features: ChapterFeatures) -> [ChapterSuggestion] {
        let scores = model.scores(features)
        let chosen = select(units: features.units, scores: scores)
        let titler = ChapterTitler(units: features.units)
        return chosen.map { i in
            ChapterSuggestion(time: features.units[i].start, score: scores[i], title: titler.title(at: i))
        }
    }

    /// Non-maximum suppression with an introduction lookback (the benchmark prototype's selector):
    /// strongest peaks first, at least `separation` apart; each peak moves back to the
    /// earliest corroborated unit within `lookback` seconds.
    public func select(units: [ChapterUnit], scores: [Float]) -> [Int] {
        var eligible: [Int] = []
        for (i, u) in units.enumerated() {
            guard ChapterFeatures.eligible(u), scores[i] >= model.threshold, u.start >= model.minStart else { continue }
            let text = u.tokens.joined(separator: " ")
            if ChapterFeatures.matches(Self.closing, text) || ChapterFeatures.matches(Self.saving, text) { continue }
            eligible.append(i)
        }
        var chosen: [Int] = []
        for peak in eligible.sorted(by: { (scores[$0], -units[$0].start) > (scores[$1], -units[$1].start) }) {
            if chosen.contains(where: { abs(units[peak].start - units[$0].start) < model.separation }) { continue }
            let earlier = eligible.filter {
                let gap = units[peak].start - units[$0].start
                return gap >= 0 && gap <= model.lookback && scores[$0] >= max(model.threshold, model.anchorRatio * scores[peak])
            }
            let anchor = earlier.min { units[$0].start < units[$1].start } ?? peak
            if chosen.allSatisfy({ abs(units[anchor].start - units[$0].start) >= model.separation }) { chosen.append(anchor) }
        }
        return chosen.sorted { units[$0].start < units[$1].start }
    }
}

/// Provisional titles: the most distinctive nouns and names in the ~2 minutes after
/// a start, compared with the whole episode (tf-idf over units).
public struct ChapterTitler: Sendable {
    let units: [ChapterUnit]
    let terms: [[(key: String, display: String, name: Bool)]]
    let documentFrequency: [String: Int]

    public init(units: [ChapterUnit]) {
        self.units = units
        let tagger = NLTagger(tagSchemes: [.nameTypeOrLexicalClass])
        var terms: [[(key: String, display: String, name: Bool)]] = []
        var df: [String: Int] = [:]
        for u in units {
            var found: [(key: String, display: String, name: Bool)] = []
            tagger.string = u.text
            tagger.enumerateTags(in: u.text.startIndex..<u.text.endIndex, unit: .word, scheme: .nameTypeOrLexicalClass,
                                 options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, range in
                let word = String(u.text[range])
                let isName = tag == .personalName || tag == .organizationName || tag == .placeName
                let isNoun = tag == .noun
                if (isName || isNoun), word.count >= 3 {
                    let key = word.lowercased()
                    if !Self.generic.contains(key) { found.append((key, word, isName || word.first!.isUppercase)) }
                }
                return true
            }
            terms.append(found)
            for k in Set(found.map(\.key)) { df[k, default: 0] += 1 }
        }
        self.terms = terms
        documentFrequency = df
    }

    static let generic: Set<String> = ["thing", "things", "way", "lot", "time", "people", "guy", "guys", "stuff", "kind", "sort",
        "week", "year", "years", "day", "days", "something", "anything", "everything", "nothing", "one", "ones", "bit",
        "topic", "topics", "story", "article", "fun", "point", "part", "fact", "question", "idea", "name", "yeah",
        "okay", "today", "episode", "show", "podcast", "end", "number", "case", "place", "jon", "eric", "mostly", "security"]

    public func title(at index: Int, window: Double = 120, maxWords: Int = 3) -> String {
        guard index < units.count else { return "Chapter" }
        let start = units[index].start
        let n = Double(units.count)
        var score: [String: Double] = [:], display: [String: String] = [:], first: [String: Double] = [:]
        var j = index
        while j < units.count, units[j].start < start + window {
            let decay = 1 - 0.5 * (units[j].start - start) / window   // earlier words matter more
            for t in terms[j] {
                let idf = log(n / Double(1 + (documentFrequency[t.key] ?? 0)))
                score[t.key, default: 0] += decay * max(0, idf) * (t.name ? 2 : 1)
                if display[t.key] == nil || t.name { display[t.key] = t.display }
                if first[t.key] == nil { first[t.key] = units[j].start }
            }
            j += 1
        }
        let top = score.filter { $0.value > 0 }.sorted { ($0.value, -first[$0.key]!) > ($1.value, -first[$1.key]!) }.prefix(maxWords)
        guard !top.isEmpty else { return "Chapter" }
        // keep them in spoken order
        let words = top.map(\.key).sorted { first[$0]! < first[$1]! }.map { k -> String in
            let d = display[k]!
            return d.first!.isUppercase ? d : d.prefix(1).uppercased() + d.dropFirst()
        }
        return words.joined(separator: ", ")
    }
}
