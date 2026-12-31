import Foundation
import NaturalLanguage

/// A spoken phrase that could be the episode title, with the evidence the ranker scores.
public struct TitleCandidate: Sendable, Equatable {
    /// Display text as spoken (edge punctuation removed).
    public var text: String
    /// Normalized key: lowercase, letters and digits only, single spaces.
    public var key: String
    public var tokens: [String]
    /// Start time (seconds) of each occurrence.
    public var occurrences: [Double]
    /// Each occurrence as a range of transcript words: start of its first word to end of its last.
    public var spans: [TitleSpan] = []
    public var features: TitleFeatures
    /// The sentence it was first said in (for the language model; not stored in labels).
    public var context: String = ""
    /// Coarse part-of-speech pattern, e.g. "adj noun" (see `TitleStyle`).
    public var pattern: String = ""
}

/// Where one occurrence of a candidate was said.
public struct TitleSpan: Sendable, Equatable, Codable {
    /// Start of the first word and end of the last word (seconds into the episode).
    public var start: Double
    public var end: Double
    /// Indices into `TitleTranscript.words` of the first and last word (inclusive).
    public var firstWord: Int
    public var lastWord: Int
    public init(start: Double, end: Double, firstWord: Int, lastWord: Int) {
        self.start = start; self.end = end; self.firstWord = firstWord; self.lastWord = lastWord
    }
}

/// Which shape rules `TitleCandidates` applies beyond the 4-word cap, fillers, pauses and host names.
public struct TitleShape: Sendable, Equatable {
    /// No start or end on a pronoun, auxiliary, conjunction or preposition (else only v1's
    /// article/preposition/conjunction end and filler/conjunction start rules).
    public var strictEdges: Bool
    /// At least one noun, name or adjective.
    public var contentWord: Bool
    public init(strictEdges: Bool, contentWord: Bool) { self.strictEdges = strictEdges; self.contentWord = contentWord }
    public static let strict = TitleShape(strictEdges: true, contentWord: true)
    /// Many of the show's titles are whole quotes that start with a pronoun ("I'm ..."), so this keeps them.
    public static let relaxed = TitleShape(strictEdges: false, contentWord: true)
    /// Only the 4-word cap, fillers, pauses and host names (experiments).
    public static let loose = TitleShape(strictEdges: false, contentWord: false)
    public static let `default` = TitleShape.relaxed
    public init?(name: String) {
        switch name {
        case "strict": self = .strict
        case "relaxed": self = .relaxed
        case "loose": self = .loose
        default: return nil
        }
    }
}

/// Named, ordered numeric features (names are the contract with the trained weights).
public struct TitleFeatures: Sendable, Equatable {
    public var values: [Double]
    public static let names: [String] = [
        "bias",
        "n1", "n2", "n3", "n4",
        "log_count", "log_count_n1", "repeated_close",
        "first_pos", "early15", "late85",
        "rarity_mean", "rarity_max", "rarity_min_content", "rare_words", "unknown_words",
        "content_frac", "stop_first", "stop_last",
        "pos_first_noun", "pos_first_verb", "pos_first_adj", "pos_first_pron", "pos_first_det", "pos_first_adv", "pos_first_other",
        "pos_last_noun", "pos_last_verb", "pos_last_adj", "pos_last_pron", "pos_last_adv", "pos_last_other",
        "noun_frac", "adj_noun", "has_name",
        "pause_before", "pause_after", "seg_whole", "seg_start", "seg_end",
        "punct_excl", "punct_question",
        "topic_burst", "topic_count", "cue_before",
        "avg_word_len", "has_digit", "gap_max", "dup_word",
        "discourse_first", "style", "phrase_df",
    ]
    public init(values: [Double]) { self.values = values }
    public var dictionary: [String: Double] { Dictionary(uniqueKeysWithValues: zip(Self.names, values)) }
    public subscript(_ name: String) -> Double { values[Self.names.firstIndex(of: name)!] }
}

/// Enumerates title candidates from a transcript: every short contiguous phrase
/// (1–4 words) inside one sentence that could stand alone as an episode title. Dropped:
/// - phrases starting or ending on a pronoun, auxiliary, conjunction or preposition
///   (or ending on an article), and phrases of only function words;
/// - phrases without a content word (a noun, name or adjective);
/// - phrases that cross or touch a filler ("um"), a repeated word ("the the"), a cut-off
///   word ("thi-") or a pause longer than `maxInnerGap`;
/// - phrases that are only numbers or the hosts' names.
/// Each distinct phrase is one candidate, with features about how and where it was said.
public enum TitleCandidates {
    /// Hard cap: published titles are 1–4 words in most modern episodes, and the target is 2–3.
    public static let maxWords = 4
    /// Longest silence allowed between two words of a candidate (seconds).
    public static let maxInnerGap = 0.8

    public static let stopwords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "of", "to", "in", "on", "at", "for", "with", "from", "by", "as",
        "is", "are", "was", "were", "be", "been", "being", "am", "im", "its", "it", "this", "that", "these", "those",
        "i", "you", "he", "she", "we", "they", "me", "him", "her", "us", "them", "my", "your", "his", "our", "their",
        "do", "does", "did", "dont", "doesnt", "didnt", "have", "has", "had", "not", "no", "yes", "yeah", "if", "then",
        "just", "like", "um", "uh", "oh", "okay", "ok", "well", "right", "really", "very", "about", "up", "out",
        "what", "which", "who", "when", "where", "how", "there", "here", "thats", "theres", "youre", "were", "theyre",
        "ive", "id", "ill", "youve", "can", "could", "would", "should", "will", "gonna", "kind", "sort", "know",
        "mean", "think", "got", "get", "go", "going", "some", "all", "any", "one", "too", "also", "now", "into",
        "than", "because", "said", "say", "says", "mhm", "hmm", "yep", "ah", "huh",
    ]
    public static let badEnd: Set<String> = [
        "a", "an", "the", "and", "or", "but", "of", "to", "with", "for", "at", "from", "by", "as", "um", "uh",
        "my", "your", "our", "their", "his", "if", "because", "than", "so", "is", "are", "was", "were", "im",
        "youre", "theyre", "were", "thats", "theres", "ive", "id", "ill", "about", "in", "on", "into", "onto", "like",
    ]
    static let badStart: Set<String> = ["um", "uh", "and", "but", "or", "of", "mhm", "hmm"]
    static let fillers: Set<String> = ["um", "uh", "mhm", "hmm", "ah", "er", "erm", "uhm", "umm", "uhh"]
    /// Pronouns (incl. possessives and contractions), auxiliaries and modals, conjunctions,
    /// prepositions: a title neither starts nor ends on one.
    public static let functionEdge: Set<String> = [
        "i", "you", "he", "she", "it", "we", "they", "me", "him", "her", "us", "them", "my", "your", "his", "its",
        "our", "their", "mine", "yours", "ours", "theirs", "myself", "yourself", "itself", "this", "that", "these",
        "those", "who", "whom", "whose", "which", "what", "im", "youre", "hes", "shes", "were", "theyre", "ive",
        "youve", "weve", "theyve", "id", "youd", "hed", "shed", "wed", "theyd", "ill", "youll", "hell", "shell",
        "well", "theyll", "thats", "theres", "whats", "itll", "lets",
        "is", "are", "was", "be", "been", "being", "am", "do", "does", "did", "have", "has", "had", "having",
        "will", "would", "can", "could", "shall", "should", "may", "might", "must", "gonna", "wanna", "gotta",
        "isnt", "arent", "wasnt", "werent", "dont", "doesnt", "didnt", "havent", "hasnt", "hadnt", "wont",
        "wouldnt", "cant", "couldnt", "shouldnt",
        "and", "or", "but", "nor", "so", "yet", "because", "if", "though", "although", "unless", "while", "whereas",
        "than", "whether",
        "of", "to", "in", "on", "at", "for", "with", "from", "by", "as", "about", "into", "onto", "over", "under",
        "after", "before", "between", "through", "during", "without", "within", "against", "among", "around",
        "upon", "via", "per", "like", "till", "until", "toward", "towards",
    ]
    /// Host names: a phrase of only these (and numbers) is not a title.
    public static let hostNames: Set<String> = ["jon", "john", "jonathan", "eric", "erik"]
    static let numberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
        "twenty", "thirty", "forty", "fifty", "hundred", "thousand", "million", "billion", "first", "second", "third",
    ]
    static let cues: Set<String> = ["title", "called", "call", "name", "named"]

    /// Lowercase letters and digits only (apostrophes dropped: "don't" -> "dont").
    public static func normalize(_ word: String) -> String {
        String(word.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    struct Token {
        var word: Int          // index in TitleTranscript.words
        var display: String
        var key: String
        var start: Double
        var end: Double
        var pos: NLTag?
        var isName: Bool
        var sentence: Int
        var segment: Int
        var trailing: Character?   // sentence punctuation after the word
        var cutOff = false         // "thi-": a word the speaker broke off
    }

    static func tokens(_ transcript: TitleTranscript) -> [Token] {
        var out: [Token] = []
        var sentence = 0
        var wordIndex = 0
        for seg in transcript.segments {
            // tag the segment as one string
            var text = ""
            var ranges: [Range<String.Index>] = []
            for w in seg {
                if !text.isEmpty { text += " " }
                let lo = text.endIndex
                text += w.text
                ranges.append(lo..<text.endIndex)
            }
            let tagger = NLTagger(tagSchemes: [.lexicalClass, .nameType])
            tagger.string = text
            var lexical: [String.Index: NLTag] = [:], names: Set<String.Index> = []
            let opts: NLTagger.Options = [.omitWhitespace, .omitPunctuation]
            tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .lexicalClass, options: opts) { tag, r in
                if let tag { lexical[r.lowerBound] = tag }
                return true
            }
            tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType, options: opts.union(.joinNames)) { tag, r in
                if let tag, [.personalName, .placeName, .organizationName].contains(tag) {
                    var i = r.lowerBound
                    while i < r.upperBound { names.insert(i); i = text.index(after: i) }
                }
                return true
            }
            for (w, r) in zip(seg, ranges) {
                defer { wordIndex += 1 }
                let key = normalize(w.text)
                let display = w.text.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
                let last = w.text.last
                let ends = last.map { ".?!".contains($0) } ?? false
                if !key.isEmpty {
                    // the tag of the first tagged word inside this word's range
                    var tag: NLTag?
                    var i = r.lowerBound
                    while i < r.upperBound, tag == nil { tag = lexical[i]; i = text.index(after: i) }
                    out.append(Token(word: wordIndex, display: display, key: key, start: w.start, end: w.end, pos: tag,
                                     isName: names.contains(r.lowerBound), sentence: sentence, segment: w.segment,
                                     trailing: ends ? last : nil, cutOff: w.text.hasSuffix("-")))
                }
                if ends { sentence += 1 }
            }
            sentence += 1
        }
        return out
    }

    /// Coarse word class used by features and `TitleStyle` patterns.
    public static func posClass(_ t: NLTag?) -> String {
        switch t {
        case .noun?: return "noun"
        case .verb?: return "verb"
        case .adjective?: return "adj"
        case .pronoun?: return "pron"
        case .determiner?: return "det"
        case .adverb?: return "adv"
        case .preposition?, .particle?: return "prep"
        case .conjunction?: return "conj"
        case .number?: return "num"
        case .interjection?: return "intj"
        default: return "other"
        }
    }

    /// Patterns for standalone phrases (published titles), tagged on their own.
    public static func pattern(of phrase: String) -> String {
        let t = TitleTranscript(segments: [phrase])
        return tokens(t).map { posClass($0.pos) }.joined(separator: " ")
    }

    static let discourse: Set<String> = ["so", "well", "yeah", "okay", "ok", "its", "thats", "anyway", "anyways", "just", "like", "oh", "now", "then", "because", "yes", "no"]

    /// Words in a display token, split at anything but letters, digits and apostrophes.
    static func visibleWords(_ display: String) -> Int {
        max(1, display.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "’") }).count)
    }

    /// The shape rules for one span (see the type's documentation).
    static func isTitleShaped(_ span: ArraySlice<Token>, shape: TitleShape) -> Bool {
        let first = span.first!, last = span.last!
        let keys = span.map(\.key)
        if badStart.contains(first.key) || badEnd.contains(last.key) { return false }
        if shape.strictEdges {
            if functionEdge.contains(first.key) || functionEdge.contains(last.key) { return false }
            let edgeClass: Set<String> = ["pron", "conj", "prep"]
            if edgeClass.contains(posClass(first.pos)) || edgeClass.contains(posClass(last.pos)) || last.pos == .determiner { return false }
        }
        if keys.allSatisfy({ stopwords.contains($0) }) { return false }
        if keys.count == 1 && keys[0].count < 3 { return false }
        // the cap counts words as a reader sees them: "well-known" and "AT&T" are two
        if span.reduce(0, { $0 + visibleWords($1.display) }) > maxWords { return false }
        guard !shape.contentWord || span.contains(where: { ($0.pos == .noun || $0.pos == .adjective || $0.isName) && !stopwords.contains($0.key) }) else {
            return false
        }
        let content = keys.filter { !stopwords.contains($0) }
        if content.allSatisfy({ hostNames.contains($0) || numberWords.contains($0) || $0.allSatisfy(\.isNumber) }) { return false }
        return true
    }

    public static func extract(from transcript: TitleTranscript, rarity: TitleWordRarity = .shared,
                               style: TitleStyle = .shared, shape: TitleShape = .default) -> [TitleCandidate] {
        let toks = tokens(transcript)
        guard !toks.isEmpty else { return [] }
        let duration = max(transcript.duration, toks.last!.end, 1)
        var wordTimes: [String: [Double]] = [:]
        for t in toks { wordTimes[t.key, default: []].append(t.start) }
        var sentenceRange: [Int: Range<Int>] = [:]
        for (i, t) in toks.enumerated() {
            let r = sentenceRange[t.sentence]
            sentenceRange[t.sentence] = (r?.lowerBound ?? i)..<(i + 1)
        }

        // a token that breaks a phrase: a filler, a cut-off word, or a word said twice in a row
        let disfluent = toks.indices.map { i in
            fillers.contains(toks[i].key) || toks[i].cutOff
                || (i > 0 && toks[i - 1].key == toks[i].key && toks[i - 1].sentence == toks[i].sentence)
                || (i + 1 < toks.count && toks[i + 1].key == toks[i].key && toks[i + 1].sentence == toks[i].sentence)
        }
        struct Occ { var index: Int; var n: Int }
        var occs: [String: [Occ]] = [:]
        var order: [String] = []
        for i in toks.indices {
            for n in 1...maxWords {
                let j = i + n - 1
                guard j < toks.count, toks[j].sentence == toks[i].sentence else { break }
                if disfluent[j] || (j > i && toks[j].start - toks[j - 1].end > maxInnerGap) { break }
                if disfluent[i] { break }
                let span = toks[i...j]
                guard isTitleShaped(span, shape: shape) else { continue }
                let key = span.map(\.key).joined(separator: " ")
                if occs[key] == nil { order.append(key) }
                occs[key, default: []].append(Occ(index: i, n: n))
            }
        }

        var out: [TitleCandidate] = []
        out.reserveCapacity(order.count)
        for key in order {
            let list = occs[key]!
            let first = list[0]
            let n = first.n
            let span = Array(toks[first.index..<(first.index + n)])
            let keys = span.map(\.key)
            let count = Double(list.count)
            let times = list.map { toks[$0.index].start }
            let spans = list.map { o in
                TitleSpan(start: toks[o.index].start, end: toks[o.index + o.n - 1].end,
                          firstWord: toks[o.index].word, lastWord: toks[o.index + o.n - 1].word)
            }
            var f = [Double](repeating: 0, count: TitleFeatures.names.count)
            func set(_ name: String, _ v: Double) { f[TitleFeatures.names.firstIndex(of: name)!] = v }
            func on(_ name: String, _ c: Bool) { if c { set(name, 1) } }
            set("bias", 1)
            set("n\(n)", 1)
            set("log_count", log(count))
            if n == 1 { set("log_count_n1", log(count)) }
            var close = false
            for k in 1..<max(1, times.count) where times[k] - times[k - 1] < 20 { close = true }
            on("repeated_close", close)
            let pos = times[0] / duration
            set("first_pos", pos)
            on("early15", pos < 0.15)
            on("late85", pos > 0.85)

            let content = keys.filter { !stopwords.contains($0) }
            let rar = keys.map { rarity.rarity($0) }
            set("rarity_mean", rar.reduce(0, +) / Double(n))
            set("rarity_max", rar.max() ?? 0)
            set("rarity_min_content", content.map { rarity.rarity($0) }.min() ?? 0)
            set("rare_words", Double(keys.filter { rarity.rarity($0) > 0.8 }.count))
            set("unknown_words", Double(keys.filter { !rarity.known($0) }.count))
            set("content_frac", Double(content.count) / Double(n))
            on("stop_first", stopwords.contains(keys[0]))
            on("stop_last", stopwords.contains(keys[n - 1]))
            let classes = span.map { posClass($0.pos) }
            let coarse: (String) -> String = { ["prep", "conj", "num", "intj"].contains($0) ? "other" : $0 }
            set("pos_first_\(coarse(classes[0]))", 1)
            let pl = coarse(classes[n - 1])
            set("pos_last_\(pl == "det" ? "other" : pl)", 1)
            let pattern = classes.joined(separator: " ")
            set("style", style.score(pattern))
            on("discourse_first", n > 1 && discourse.contains(keys[0]))
            if n > 1 { set("phrase_df", log1p(Double(rarity.phraseCount(key)))) }
            let nouns = span.filter { $0.pos == .noun }.count
            set("noun_frac", Double(nouns) / Double(n))
            on("adj_noun", n >= 2 && span[n - 2].pos == .adjective && span[n - 1].pos == .noun)
            on("has_name", span.contains { $0.isName })

            // timing and segment shape, averaged over occurrences
            var before = 0.0, after = 0.0, whole = 0.0, segStart = 0.0, segEnd = 0.0, excl = 0.0, quest = 0.0, cue = 0.0
            for o in list {
                let a = o.index, b = o.index + o.n - 1
                before += a > 0 ? min(2, max(0, toks[a].start - toks[a - 1].end)) : 2
                after += b + 1 < toks.count ? min(2, max(0, toks[b + 1].start - toks[b].end)) : 2
                let startsSeg = a == 0 || toks[a - 1].sentence != toks[a].sentence
                let endsSeg = b + 1 == toks.count || toks[b + 1].sentence != toks[b].sentence
                if startsSeg && endsSeg { whole += 1 }
                if startsSeg { segStart += 1 }
                if endsSeg { segEnd += 1 }
                if toks[b].trailing == "!" { excl += 1 }
                if toks[b].trailing == "?" { quest += 1 }
                if toks[max(0, a - 10)..<a].contains(where: { cues.contains($0.key) }) { cue += 1 }
            }
            set("pause_before", before / count)
            set("pause_after", after / count)
            set("seg_whole", whole / count)
            set("seg_start", segStart / count)
            set("seg_end", segEnd / count)
            set("punct_excl", excl / count)
            set("punct_question", quest / count)
            set("cue_before", min(1, cue))

            // topic salience: the phrase's rarest content word, said often and in a burst
            if let topic = content.max(by: { rarity.rarity($0) < rarity.rarity($1) }), let ts = wordTimes[topic] {
                set("topic_count", log(Double(ts.count)))
                let t0 = times[0]
                let near = ts.filter { abs($0 - t0) < 120 }.count
                let expected = Double(ts.count) * 240 / duration
                set("topic_burst", log((Double(near) + 1) / (expected + 1)))
            }
            set("avg_word_len", Double(keys.reduce(0) { $0 + $1.count }) / Double(n) / 10)
            on("has_digit", keys.contains { $0.contains(where: \.isNumber) })
            set("gap_max", n > 1 ? (1..<n).map { span[$0].start - span[$0 - 1].end }.max()! : 0)
            on("dup_word", Set(keys).count < n)

            let text = span.map(\.display).joined(separator: " ")
            let sr = sentenceRange[span[0].sentence]!
            let sentence = toks[max(sr.lowerBound, first.index - 15)..<min(sr.upperBound, first.index + n + 15)]
            out.append(TitleCandidate(text: text, key: key, tokens: keys, occurrences: times, spans: spans,
                                      features: TitleFeatures(values: f),
                                      context: sentence.map(\.display).joined(separator: " "), pattern: pattern))
        }
        return out
    }
}
