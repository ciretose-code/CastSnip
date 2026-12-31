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
    /// The whole of one or two units that end a topic: "Anyway. All right."
    static let signOff = try! NSRegularExpression(pattern: #"^(?:(?:so|but|and) )?anyway (?:all right|alright|okay|ok)$"#)
    static let soMovingOn = try! NSRegularExpression(pattern: #"^so moving on\b"#)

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
            let start = opening(of: i, in: features.units)
            return ChapterSuggestion(time: features.units[start].start, score: scores[i], title: titler.title(at: start))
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

    /// The unit a chosen peak's chapter starts at: the beginning of the peak's own sentence, or the
    /// first sentence after a sign-off when nothing from there to the peak announces a topic. Reaches
    /// back at most half of `separation`, so a start never passes the chapter before it.
    func opening(of peak: Int, in units: [ChapterUnit]) -> Int {
        let earliest = max(model.minStart, units[peak].start - model.separation / 2)
        let sentence = Self.sentenceStart(of: peak, in: units, earliest: earliest)
        guard !units[sentence...peak].contains(where: Self.announcesTopic) else { return sentence }
        var k = sentence
        while k > 0, units[k].start >= earliest, !Self.isRemark(units[k]), !Self.announcesTopic(units[k]) {
            if Self.followsSignOff(at: k, in: units) {
                return Self.firstEligibleSentence(from: k, through: sentence, in: units)
            }
            k -= 1
        }
        return sentence
    }

    /// Evaluate whole sentences after a sign-off, retaining a short opening fragment when its
    /// continuation makes the sentence eligible.
    static func firstEligibleSentence(from start: Int, through last: Int, in units: [ChapterUnit]) -> Int {
        var k = start
        while k < last {
            var end = k
            while end < last, !followsSentenceBoundary(at: end + 1, in: units), !isSentenceOpener(units[end + 1]) {
                end += 1
            }
            let text = units[k...end].map(\.text).joined(separator: " ")
            let sentence = ChapterUnit(start: units[k].start, end: units[end].end, text: text)
            if ChapterFeatures.eligible(sentence) { return k }
            k = end + 1
        }
        return last
    }

    /// The unit that begins the sentence `peak` continues (units also split at pauses and at a word
    /// limit), or `peak` when the transcript doesn't show one.
    static func sentenceStart(of peak: Int, in units: [ChapterUnit], earliest: Double) -> Int {
        var k = peak
        while k > 0, units[k].start >= earliest, !isRemark(units[k]) {
            if followsSentenceBoundary(at: k, in: units) { return k }
            // A capital or a discourse opener can begin a sentence after a missing full stop.
            if isSentenceOpener(units[k]) { return peak }
            k -= 1
        }
        return peak
    }

    static func followsSentenceBoundary(at index: Int, in units: [ChapterUnit]) -> Bool {
        if let c = units[index - 1].text.last, ".!?".contains(c) { return true }
        return followsSignOff(at: index, in: units)
    }

    static func followsSignOff(at index: Int, in units: [ChapterUnit]) -> Bool {
        let last = units[index - 1].tokens
        let lastTwo = index > 1 ? units[index - 2].tokens + last : last
        return [last, lastTwo].contains { ChapterFeatures.matches(signOff, $0.joined(separator: " ")) }
    }

    static func isSentenceOpener(_ u: ChapterUnit) -> Bool {
        let first = u.tokens.first ?? ""
        let second = u.tokens.dropFirst().first ?? ""
        // Include the two-word discourse openers used by the unit splitter.
        return u.text.first(where: \.isLetter)?.isUppercase == true
            || ChapterUnits.clauseStarts.contains(first)
            || (first == "how" && second == "about")
            || (first == "moving" && second == "on")
            || (first == "my" && ["something", "fun", "topic", "story", "article"].contains(second))
    }

    /// A remark that closes a topic or puts one off: never a start.
    static func isRemark(_ u: ChapterUnit) -> Bool {
        let text = u.tokens.joined(separator: " ")
        return ChapterFeatures.matches(closing, text) || ChapterFeatures.matches(saving, text)
    }

    /// Follow-up, "something fun", "what have you got", "my topic", "moving on" and the like.
    static func announcesTopic(_ u: ChapterUnit) -> Bool {
        let text = u.tokens.joined(separator: " ")
        return (ChapterFeatures.cueRegex.prefix(4) + [ChapterFeatures.cueRegex[7], Self.soMovingOn, ChapterFeatures.jumpIn, ChapterFeatures.topicWord])
            .contains { ChapterFeatures.matches($0, text) }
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
