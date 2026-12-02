import Foundation

/// How unusual a word is for this show: inverse document frequency over the
/// training episodes' transcripts (words heard in at least 3 episodes; anything
/// else counts as rare), plus common multi-word phrases. Bundled as
/// `title-word-df.json`. Keys are stored as FNV-1a 64-bit hashes (`key(_:)`), so
/// the bundled table does not contain transcript text.
public struct TitleWordRarity: Sendable {
    public var episodes: Int
    public var df: [String: Int]
    /// Multi-word phrases heard in at least 6 training episodes (generic speech), with their counts.
    public var phrases: [String: Int]

    /// Tables keyed by plain text (tests) are hashed here.
    public init(episodes: Int, df: [String: Int], phrases: [String: Int] = [:]) {
        self.init(episodes: episodes, hashedDF: Dictionary(df.map { (Self.key($0.key), $0.value) }, uniquingKeysWith: max),
                  hashedPhrases: Dictionary(phrases.map { (Self.key($0.key), $0.value) }, uniquingKeysWith: max))
    }

    init(episodes: Int, hashedDF: [String: Int], hashedPhrases: [String: Int]) {
        self.episodes = episodes; self.df = hashedDF; self.phrases = hashedPhrases
    }

    /// FNV-1a 64-bit of the UTF-8 text, as 16 lowercase hex digits (matches `title_model/train.py`).
    public static func key(_ text: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in text.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        let hex = String(h, radix: 16)
        return String(repeating: "0", count: 16 - hex.count) + hex
    }

    public static let shared: TitleWordRarity = {
        if let url = Bundle.module.url(forResource: "title-word-df", withExtension: "json"),
           let r = try? load(url) { return r }
        return TitleWordRarity(episodes: 1, df: [:])
    }()

    public static func load(_ url: URL) throws -> TitleWordRarity {
        struct File: Decodable { var episodes: Int; var df: [String: Int]; var phrases: [String: Int]? }
        let f = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
        return TitleWordRarity(episodes: f.episodes, hashedDF: f.df, hashedPhrases: f.phrases ?? [:])
    }

    public func known(_ word: String) -> Bool { df[Self.key(word)] != nil }

    public func phraseCount(_ phrase: String) -> Int { phrases[Self.key(phrase)] ?? 0 }

    /// 0 (in every episode) ... 1 (never seen in training).
    public func rarity(_ word: String) -> Double {
        let n = Double(episodes)
        let d = Double(df[Self.key(word)] ?? 0)
        return log((n + 1) / (d + 1)) / log(n + 1)
    }
}

/// How much a part-of-speech pattern looks like a published title rather than an
/// arbitrary spoken phrase: log P(pattern | title) - log P(pattern | candidate),
/// from training titles and candidates. Bundled as `title-style.json`.
public struct TitleStyle: Sendable {
    public var patterns: [String: Double]
    public var unseen: Double

    public init(patterns: [String: Double], unseen: Double) { self.patterns = patterns; self.unseen = unseen }

    public static let shared: TitleStyle = {
        if let url = Bundle.module.url(forResource: "title-style", withExtension: "json"),
           let s = try? load(url) { return s }
        return TitleStyle(patterns: [:], unseen: 0)
    }()

    public static func load(_ url: URL) throws -> TitleStyle {
        struct File: Decodable { var patterns: [String: Double]; var unseen: Double }
        let f = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
        return TitleStyle(patterns: f.patterns, unseen: f.unseen)
    }

    public func score(_ pattern: String) -> Double { patterns[pattern] ?? unseen }
}

/// Logistic scorer over `TitleFeatures`, trained offline by `title_model/train.py`
/// on published titles that were spoken in their episodes. Bundled as `title-ranker.json`.
public struct TitleRanker: Sendable {
    public struct Scored: Sendable {
        public var candidate: TitleCandidate
        public var score: Double
    }

    public var names: [String]
    public var weights: [Double]
    public var mean: [Double]
    public var scale: [Double]
    public var version: String
    /// Optional tanh hidden layer (rows = units) added to the linear score.
    public var hidden: [[Double]]?
    public var hiddenBias: [Double]?
    public var out: [Double]?

    public init(names: [String], weights: [Double], mean: [Double], scale: [Double], version: String,
                hidden: [[Double]]? = nil, hiddenBias: [Double]? = nil, out: [Double]? = nil) {
        self.names = names; self.weights = weights; self.mean = mean; self.scale = scale; self.version = version
        self.hidden = hidden; self.hiddenBias = hiddenBias; self.out = out
    }

    public static let `default`: TitleRanker = {
        if let url = Bundle.module.url(forResource: "title-ranker", withExtension: "json"),
           let r = try? load(url) { return r }
        // Untrained fallback: prefer short, rare, repeated phrases.
        var w = [Double](repeating: 0, count: TitleFeatures.names.count)
        for (name, v) in [("rarity_mean", 2.0), ("log_count", 0.5), ("n2", 0.5), ("n3", 0.3), ("stop_last", -1.0)] {
            w[TitleFeatures.names.firstIndex(of: name)!] = v
        }
        return TitleRanker(names: TitleFeatures.names, weights: w, mean: w.map { _ in 0 }, scale: w.map { _ in 1 }, version: "fallback")
    }()

    public static func load(_ url: URL) throws -> TitleRanker {
        struct File: Decodable {
            var names: [String]; var weights: [Double]; var mean: [Double]; var scale: [Double]; var version: String
            var hidden: [[Double]]?; var hiddenBias: [Double]?; var out: [Double]?
        }
        let f = try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
        return TitleRanker(names: f.names, weights: f.weights, mean: f.mean, scale: f.scale, version: f.version,
                           hidden: f.hidden, hiddenBias: f.hiddenBias, out: f.out)
    }

    /// Column of each named weight in `TitleFeatures.values` (nil: feature unknown, contributes 0).
    private var columns: [Int?] { names.map { TitleFeatures.names.firstIndex(of: $0) } }

    public func score(_ f: TitleFeatures) -> Double { score(f, columns: columns) }

    func score(_ f: TitleFeatures, columns: [Int?]) -> Double {
        var z = [Double](repeating: 0, count: names.count)
        for i in names.indices {
            guard let j = columns[i] else { continue }
            let sc = scale[i] == 0 ? 1 : scale[i]
            z[i] = names[i] == "bias" ? 1 : (f.values[j] - mean[i]) / sc
        }
        var s = zip(weights, z).reduce(0) { $0 + $1.0 * $1.1 }
        if let hidden, let hiddenBias, let out {
            for (u, row) in hidden.enumerated() {
                s += out[u] * tanh(zip(row, z).reduce(hiddenBias[u]) { $0 + $1.0 * $1.1 })
            }
        }
        return s
    }

    public func rank(_ candidates: [TitleCandidate]) -> [Scored] {
        let cols = columns
        return candidates.map { Scored(candidate: $0, score: score($0.features, columns: cols)) }.sorted { $0.score > $1.score }
    }

    /// The best `count` candidates that are not near-duplicates of a better one
    /// (one phrase containing the other, or sharing the same rarest word).
    ///
    /// One exception: a phrase that is usually the start of a longer candidate
    /// ("porcupines collect" vs "porcupines collect bones", see `completes`) is replaced by the
    /// best-scored such candidate in `pool`, however low it ranks, if `accept` takes it (and so on,
    /// up to `TitleCandidates.maxWords`). If that longer phrase overlaps a pick, the phrase is skipped.
    /// `pool` defaults to `ranked`; pass the full ranked list when `ranked` is a filtered view.
    public static func diverse<S: Sequence>(_ ranked: S, count: Int, rarity: TitleWordRarity = .shared,
                                            pool: [Scored]? = nil, accept: (Scored) -> Bool = { _ in true }) -> [Scored]
    where S.Element == Scored {
        guard count > 0 else { return [] }
        // longer candidates by their first 1...(maxWords-1) words, in ranked order
        var byPrefix: [String: [Scored]] = [:]
        for c in pool ?? Array(ranked) where c.candidate.tokens.count > 1 {
            for k in 1..<c.candidate.tokens.count {
                byPrefix[c.candidate.tokens.prefix(k).joined(separator: " "), default: []].append(c)
            }
        }
        var picked: [Scored] = []
        var topics: [String?] = []
        func topic(_ c: TitleCandidate) -> String? {
            c.tokens.filter { !TitleCandidates.stopwords.contains($0) }.max(by: { rarity.rarity($0) < rarity.rarity($1) })
        }
        func overlaps(_ a: TitleCandidate, _ b: TitleCandidate) -> Bool {
            " \(a.key) ".contains(" \(b.key) ") || " \(b.key) ".contains(" \(a.key) ")
        }
        for s in ranked {
            if picked.contains(where: { overlaps($0.candidate, s.candidate) }) { continue }
            // the most complete form: follow completions while one exists (at most maxWords words).
            // A completion that overlaps a pick means this phrase is already represented: skip it.
            var best = s
            var blocked = false
            while let next = byPrefix[best.candidate.key]?.first(where: { completes($0.candidate, fragment: best.candidate) && accept($0) }) {
                if picked.contains(where: { overlaps($0.candidate, next.candidate) }) { blocked = true; break }
                best = next
            }
            if blocked { continue }
            let t = topic(best.candidate)
            if let t, topics.contains(t) { continue }
            picked.append(best)
            topics.append(t)
            if picked.count == count { break }
        }
        return picked
    }

    /// Whether `longer` continues `fragment` (the same words, then more, ending on a noun, at most
    /// `TitleCandidates.maxWords` words) in most of the places `fragment` was said: `longer` was
    /// said at least twice, in at least half of `fragment`'s occurrences (one may have been misheard).
    /// This counts occurrences instead of trusting the tagger, which often reads a verb between
    /// two nouns ("porcupines collect bones") as a noun. Requiring part of speech as well (fragment
    /// ending on a verb, adjective, determiner or preposition) changed nothing in cross-validation,
    /// and allowing open-class fragments without the count pulled in phrases said once.
    static func completes(_ longer: TitleCandidate, fragment: TitleCandidate) -> Bool {
        longer.tokens.count > fragment.tokens.count && longer.tokens.count <= TitleCandidates.maxWords
            && longer.tokens.starts(with: fragment.tokens)
            && longer.pattern.split(separator: " ").last == "noun"
            && longer.occurrences.count >= 2 && 2 * longer.occurrences.count >= fragment.occurrences.count
    }
}
