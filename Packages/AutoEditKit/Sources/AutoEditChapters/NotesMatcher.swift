import AutoEditKit
import Foundation

/// Matches the episode notes' topics to chapters by what is said in each chapter.
///
/// Each chapter's range runs from its start to the next chapter's start (the last one to
/// the end). Its spoken words are a document; each topic's heading, body and link texts
/// are a query, scored with BM25 over content words (stopwords dropped, light stemming;
/// idf from the chapters). Topics are usually discussed in order, so the topics are
/// assigned with a monotonic alignment: chapter by chapter, a topic index never goes
/// back (a topic may span two chapters at a small cost; a chapter may get no topic).
public enum NotesMatcher {
    public struct Match: Sendable, Equatable {
        public var topic: Int?
        /// The assigned topic's share of this chapter's normalized similarity to all topics (0–1).
        public var confidence: Double
        /// BM25 per topic (for a popup ordered by similarity).
        public var scores: [Double]
    }

    /// `starts`: chapter start times (output seconds, ascending). Returns one match per chapter.
    public static func match(topics: [String], transcript: ChapterTranscript, starts: [Double]) -> [Match] {
        let words = transcript.words
        var docs: [[String]] = []
        for (i, s) in starts.enumerated() {
            let e = i + 1 < starts.count ? starts[i + 1] : .infinity
            docs.append(terms(ChapterText.join(words.filter { ($0.start + $0.end) / 2 >= s && ($0.start + $0.end) / 2 < e }.map(\.text))))
        }
        return match(topics: topics.map(terms), documents: docs)
    }

    /// Text of a chapter range (for title candidates and tests).
    public static func words(in transcript: ChapterTranscript, from start: Double, to end: Double) -> [ChapterTranscript.Word] {
        transcript.words.filter { ($0.start + $0.end) / 2 >= start && ($0.start + $0.end) / 2 < end }
    }

    public static func match(topics: [[String]], documents docs: [[String]]) -> [Match] {
        guard !docs.isEmpty else { return [] }
        let scores = bm25(queries: topics, documents: docs)
        let top = scores.flatMap { $0 }.max() ?? 0
        guard !topics.isEmpty, top > 0 else {
            return docs.map { _ in Match(topic: nil, confidence: 0, scores: Array(repeating: 0, count: topics.count)) }
        }
        // how well a chapter fits a topic relative to the chapter's best topic and to the
        // topic's best chapter (so a short topic, like the intro's two lines, still counts)
        let rowMax = scores.map { $0.max() ?? 0 }
        let colMax = topics.indices.map { t in scores.map { $0[t] }.max() ?? 0 }
        let norm = scores.indices.map { c in
            topics.indices.map { t in
                rowMax[c] > 0 && colMax[t] > 0 ? (scores[c][t] / rowMax[c] * scores[c][t] / colMax[t]).squareRoot() : 0
            }
        }
        let path = align(norm)
        return docs.indices.map { c in
            let total = norm[c].reduce(0, +)
            let t = path[c]
            return Match(topic: t, confidence: t.map { total > 0 ? norm[c][$0] / total : 0 } ?? 0, scores: scores[c])
        }
    }

    /// Below this normalized similarity a chapter is better left without a topic.
    static let threshold = 0.3
    /// A second chapter on the same topic counts this fraction of its similarity.
    static let repeatWeight = 0.5

    /// Best monotonic assignment: maximize the sum of (similarity - threshold).
    static func align(_ s: [[Double]]) -> [Int?] {
        let n = s.count, m = s.first?.count ?? 0
        guard n > 0, m > 0 else { return Array(repeating: nil, count: n) }
        // state j = last topic used so far (-1 = none yet), index j + 1
        var best = [Double](repeating: -.infinity, count: m + 1)
        best[0] = 0
        var back = [[(prev: Int, pick: Int?)]](repeating: [], count: n)
        for c in 0..<n {
            var next = [Double](repeating: -.infinity, count: m + 1)
            var from = [(prev: Int, pick: Int?)](repeating: (0, nil), count: m + 1)
            // running best over states ≤ j (for picking a new topic j)
            var runBest = -Double.infinity, runState = 0
            for j in 0...m {
                // no topic for this chapter: stay
                if best[j] > next[j] { next[j] = best[j]; from[j] = (j, nil) }
                if j >= 1 {
                    let t = j - 1
                    // a new topic t after any earlier state < j
                    if runBest > -.infinity {
                        let v = runBest + s[c][t] - threshold
                        if v > next[j] { next[j] = v; from[j] = (runState, t) }
                    }
                    // the same topic as the previous chapter
                    if best[j] > -.infinity {
                        let v = best[j] + repeatWeight * s[c][t] - threshold
                        if v > next[j] { next[j] = v; from[j] = (j, t) }
                    }
                }
                if best[j] > runBest { runBest = best[j]; runState = j }
            }
            back[c] = from
            best = next
        }
        var state = best.indices.max { best[$0] < best[$1] } ?? 0
        var out = [Int?](repeating: nil, count: n)
        for c in stride(from: n - 1, through: 0, by: -1) {
            let step = back[c][state]
            out[c] = step.pick
            state = step.prev
        }
        return out
    }

    static func bm25(queries: [[String]], documents docs: [[String]], k1: Double = 1.2, b: Double = 0.75) -> [[Double]] {
        let n = Double(docs.count)
        let avg = max(1, docs.map { Double($0.count) }.reduce(0, +) / n)
        let tfs = docs.map { Dictionary($0.map { ($0, 1.0) }, uniquingKeysWith: +) }
        var df: [String: Double] = [:]
        for tf in tfs { for k in tf.keys { df[k, default: 0] += 1 } }
        return docs.indices.map { d in
            let len = Double(docs[d].count)
            return queries.map { q in
                var score = 0.0
                for (term, qtf) in Dictionary(q.map { ($0, 1.0) }, uniquingKeysWith: +) {
                    guard let f = tfs[d][term], let dfi = df[term] else { continue }
                    let idf = log(1 + (n - dfi + 0.5) / (dfi + 0.5))
                    score += idf * (f * (k1 + 1)) / (f + k1 * (1 - b + b * len / avg)) * (1 + log(qtf))
                }
                return score
            }
        }
    }

    /// Content words: lowercased, stopwords and short words dropped, light stemming.
    public static func terms(_ text: String) -> [String] {
        ChapterText.tokens(text).compactMap { w in
            let t = w.replacingOccurrences(of: "'s", with: "").replacingOccurrences(of: "'", with: "")
            guard t.count >= 3 || t.allSatisfy(\.isNumber), !stopwords.contains(t) else { return nil }
            return stem(t)
        }
    }

    static func stem(_ w: String) -> String {
        guard w.count > 4, !w.allSatisfy(\.isNumber) else { return w }
        for (suffix, keep) in [("ies", "y"), ("ing", ""), ("ed", ""), ("es", ""), ("s", "")] where w.hasSuffix(suffix) {
            let base = String(w.dropLast(suffix.count)) + keep
            if base.count >= 3 && !(suffix == "s" && w.hasSuffix("ss")) { return base }
        }
        return w
    }

    static let stopwords: Set<String> = Set("""
        a about above after again against all also am an and any are aren as at be because been before being below between both \
        but by can cannot could did didn do does doesn doing don down during each even ever every few for from further get gets \
        getting got gonna had has have having he her here hers herself him himself his how i if in into is isn it its itself \
        just know kind like lot make made many may me might more most much must my myself no nor not now of off oh ok okay on \
        once one only or other our ours ourselves out over own pretty probably put really right said same say says see she \
        should so some something still such sure take than that the their theirs them themselves then there these they thing \
        things think this those though through to too um uh under until up us very was wasn way we well were weren what when \
        where which while who whom why will with won would yeah yes you your yours yourself yourselves actually basically \
        going want wanna mean means guess maybe let lets look looks new news week story stories via https http www com
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
