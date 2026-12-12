import Foundation
import NaturalLanguage

/// Per-unit feature rows for the boundary scorer.
///
/// Row layout: `dense` (fixed `denseCount` values, see `denseNames`) followed by
/// `hashBuckets` hashed n-gram slots (FNV-1a, stable across runs and languages).
/// Everything is computed from the transcript alone: no file names, episode numbers
/// or metadata.
public struct ChapterFeatures: Codable, Sendable {
    public static let defaultHashBuckets = 4096
    public static let embeddingProjection = 32
    public static let featureVersion = "chapter-features-v1"

    public var featureVersion = ChapterFeatures.featureVersion
    public var audioSHA256: String
    public var duration: Double
    public var hashBuckets: Int
    public var units: [ChapterUnit]
    /// Dense values per unit, `denseCount` each.
    public var dense: [[Float]]
    /// Hashed sparse values per unit: bucket index -> value.
    public var sparse: [[Int: Float]]

    public static var denseNames: [String] {
        var n = ["bias", "frac", "frac2"]
        n += (0..<10).map { "pos\($0)" }
        n += ["pauseBefore", "pauseAfter", "len", "lenPrev", "lenNext", "lexNovelty45", "lexNovelty120"]
        n += cuePatterns.indices.map { "cue\($0)" }
        n += ["question", "jumpIn", "topicWord", "questionTopic", "questionFrac", "eligible"]
        n += ["simCurB45", "simCurA45", "simB45A45", "simB120A120", "simB240A240", "simCurB240", "simCurA240",
              "simB240A45", "simPrevCur", "simCurNext", "depth45", "depth120", "hasEmbedding"]
        n += (0..<embeddingProjection).map { "projCur\($0)" }
        n += (0..<embeddingProjection).map { "projDiff\($0)" }
        return n
    }
    public static var denseCount: Int { denseNames.count }

    // Structural cues of the show (the benchmark prototype's set): broad context, not hard rules.
    static let cuePatterns: [String] = [
        #"follow\s?up"#,
        #"(something|your|my|for|of) fun|fun (thing|tonight|fact)"#,
        #"what.{0,35}(got|have|topic|fun|bring|pull|pick|choose)"#,
        #"(my|your|first|second|next) (topic|story|article|one)"#,
        #"(i|we) (have|had|saw|found|brought|read|chose|picked)"#,
        #"^(all right|alright|okay|ok|well|so|speaking)"#,
        #"(that's|that was|this was|there you go).{0,25}(my|our|the).{0,15}(fun|topic|story|article)"#,
        #"^(and |but )?(anyway|moving on)"#,
        #"(fun|topic).{0,20}(will|later)|(?:will|wait|save|later).{0,30}(fun|topic)"#,
    ]
    static let cueRegex = cuePatterns.map { try! NSRegularExpression(pattern: $0) }
    static let jumpIn = try! NSRegularExpression(pattern: #"jump.{0,15}in|ready.{0,20}topic|(?:i|we) (grabbed|picked|chose|pulled)"#)
    static let topicWord = try! NSRegularExpression(pattern: #"\btopics?\b"#)
    static let stop: Set<String> = Set("a an the is are was were to of and or i you we it that this in on for with as be have has had do did at so but my your they he she its im just like yeah right well okay um uh know really".split(separator: " ").map(String.init))

    static func matches(_ r: NSRegularExpression, _ s: String) -> Bool {
        r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// FNV-1a 64-bit over UTF-8; identical in Python (`chapters/features.py` does not
    /// need it, but keep it stable: model weights depend on it).
    public static func fnv1a(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return h
    }

    /// Fixed pseudo-random projection (512 -> `embeddingProjection`), seeded; never fitted.
    static let projection: [[Float]] = {
        var state: UInt64 = 0x9E3779B97F4A7C15
        func next() -> Double {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Double(state >> 11) / Double(1 << 53)
        }
        let scale = 1 / Float(Double(embeddingProjection).squareRoot())
        return (0..<512).map { _ in
            (0..<embeddingProjection).map { _ in
                let u1 = max(next(), 1e-12), u2 = next()
                return Float((-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)) * scale
            }
        }
    }()

    /// Sentence embeddings for each unit (NaturalLanguage, on-device). Unit-normalized; nil when unavailable.
    public static func embeddings(_ units: [ChapterUnit]) -> [[Float]?] {
        guard NLEmbedding.sentenceEmbedding(for: .english) != nil else { return units.map { _ in nil } }
        // Chunks in parallel, one embedding instance per chunk (instances aren't shared across threads).
        let chunks = max(1, min(8, ProcessInfo.processInfo.activeProcessorCount / 2))
        let size = (units.count + chunks - 1) / chunks
        let lock = NSLock()
        nonisolated(unsafe) var out = [[Float]?](repeating: nil, count: units.count)   // written under `lock`
        DispatchQueue.concurrentPerform(iterations: chunks) { c in
            guard let model = NLEmbedding.sentenceEmbedding(for: .english) else { return }
            let lo = c * size, hi = min(units.count, lo + size)
            guard lo < hi else { return }
            var local: [[Float]?] = []
            for u in units[lo..<hi] {
                guard u.tokens.count >= 2, let v = model.vector(for: u.text) else { local.append(nil); continue }
                let f = v.map(Float.init)
                let n = sqrt(f.reduce(0) { $0 + $1 * $1 })
                local.append(n > 0 ? f.map { $0 / n } : nil)
            }
            lock.lock(); out.replaceSubrange(lo..<hi, with: local); lock.unlock()
        }
        return out
    }

    public static func analyze(_ t: ChapterTranscript, hashBuckets: Int = defaultHashBuckets) throws -> ChapterFeatures {
        let units = ChapterUnits.make(t)
        guard !units.isEmpty else { throw ChapterError.emptyTranscript }
        return compute(units: units, embeddings: embeddings(units), duration: t.duration, sha256: t.audioSHA256, hashBuckets: hashBuckets)
    }

    static func eligible(_ u: ChapterUnit) -> Bool {
        let w = u.tokens
        let text = w.joined(separator: " ")
        let shortHandoff = w.count >= 3 && ["what", "how", "what'd"].contains(w[0]) && u.text.contains("?")
        let shortHeading = w.count >= 3 && (text.hasPrefix("my fun") || text.hasPrefix("your fun") || text.hasPrefix("my something fun")
            || text.hasPrefix("your something fun") || text.hasPrefix("my topic") || text.hasPrefix("my story") || text.hasPrefix("my article"))
        if (w.count < 4 && !(shortHandoff || shortHeading)) || Set(w).count < 3 { return false }
        return true
    }

    public static func compute(units: [ChapterUnit], embeddings: [[Float]?], duration: Double, sha256: String,
                               hashBuckets: Int) -> ChapterFeatures {
        let n = units.count
        let D = 512
        let dur = max(duration, units.last!.end, 1)
        let content = units.map { $0.tokens.filter { !stop.contains($0) } }

        // Prefix sums of word-weighted embeddings, for window means.
        var prefix = [[Float]](repeating: [Float](repeating: 0, count: D), count: n + 1)
        var weightPrefix = [Float](repeating: 0, count: n + 1)
        for i in 0..<n {
            prefix[i + 1] = prefix[i]
            weightPrefix[i + 1] = weightPrefix[i]
            if let e = embeddings[i] {
                let w = Float(min(40, max(1, units[i].tokens.count)))
                for k in 0..<D { prefix[i + 1][k] += w * e[k] }
                weightPrefix[i + 1] += w
            }
        }
        let starts = units.map(\.start)
        func lowerBound(_ x: Double) -> Int {
            var lo = 0, hi = n
            while lo < hi { let m = (lo + hi) / 2; if starts[m] < x { lo = m + 1 } else { hi = m } }
            return lo
        }
        func mean(_ a: Int, _ b: Int) -> [Float]? {   // units a..<b
            guard b > a, weightPrefix[b] - weightPrefix[a] > 0 else { return nil }
            var v = [Float](repeating: 0, count: D)
            for k in 0..<D { v[k] = prefix[b][k] - prefix[a][k] }
            let norm = sqrt(v.reduce(0) { $0 + $1 * $1 })
            return norm > 0 ? v.map { $0 / norm } : nil
        }
        func dot(_ a: [Float]?, _ b: [Float]?) -> Float {
            guard let a, let b else { return 0 }
            var s: Float = 0
            for k in 0..<D { s += a[k] * b[k] }
            return s
        }
        func bagCosine(_ a: Int, _ b: Int, _ c: Int, _ d: Int) -> Float {
            var x: [String: Float] = [:], y: [String: Float] = [:]
            for j in a..<b { for t in content[j] { x[t, default: 0] += 1 } }
            for j in c..<d { for t in content[j] { y[t, default: 0] += 1 } }
            guard !x.isEmpty, !y.isEmpty else { return 0 }
            let dt = x.reduce(Float(0)) { $0 + $1.value * (y[$1.key] ?? 0) }
            let nx = sqrt(x.values.reduce(0) { $0 + $1 * $1 }), ny = sqrt(y.values.reduce(0) { $0 + $1 * $1 })
            return dt / (nx * ny)
        }
        func project(_ v: [Float]?) -> [Float] {
            var out = [Float](repeating: 0, count: embeddingProjection)
            guard let v else { return out }
            for k in 0..<D where v[k] != 0 { for j in 0..<embeddingProjection { out[j] += v[k] * projection[k][j] } }
            return out
        }

        var dense: [[Float]] = []
        var sparse: [[Int: Float]] = []
        dense.reserveCapacity(n); sparse.reserveCapacity(n)
        for i in 0..<n {
            let u = units[i]
            let frac = Float(u.start / dur)
            var row: [Float] = [1, frac, frac * frac]
            for c in stride(from: Float(0.05), through: 0.951, by: 0.1) { row.append(exp(-pow((frac - c) / 0.13, 2))) }
            let pauseBefore = i > 0 ? u.start - units[i - 1].end : u.start
            let pauseAfter = i + 1 < n ? units[i + 1].start - u.end : 0
            row.append(Float(min(3, max(0, pauseBefore))))
            row.append(Float(min(3, max(0, pauseAfter))))
            row.append(Float(min(u.tokens.count, 40)) / 40)
            row.append(i > 0 ? Float(min(units[i - 1].tokens.count, 40)) / 40 : 0)
            row.append(i + 1 < n ? Float(min(units[i + 1].tokens.count, 40)) / 40 : 0)
            let b45 = lowerBound(u.start - 45), a45 = lowerBound(u.start + 45)
            let b120 = lowerBound(u.start - 120), a120 = lowerBound(u.start + 120)
            let b240 = lowerBound(u.start - 240), a240 = lowerBound(u.start + 240)
            row.append(1 - bagCosine(b45, i, i, a45))
            row.append(1 - bagCosine(b120, i, i, a120))
            let text = u.tokens.prefix(25).joined(separator: " ")
            var cues: [Bool] = []
            for r in cueRegex {
                let hit = matches(r, text)
                cues.append(hit)
                row.append(hit ? 3 : 0)
            }
            let question: Float = u.text.contains("?") ? 1 : 0
            let topic: Float = matches(topicWord, text) ? 1 : 0
            row += [question, matches(jumpIn, text) ? 1 : 0, topic, question * topic, question * frac, eligible(u) ? 1 : 0]

            let cur = embeddings[i]
            let before45 = mean(b45, i), after45 = mean(i, a45)
            let before120 = mean(b120, i), after120 = mean(i, a120)
            let before240 = mean(b240, i), after240 = mean(i, a240)
            let simB45A45 = dot(before45, after45), simB120A120 = dot(before120, after120)
            row += [dot(cur, before45), dot(cur, after45), simB45A45, simB120A120, dot(before240, after240),
                    dot(cur, before240), dot(cur, after240), dot(before240, after45),
                    i > 0 ? dot(embeddings[i - 1], cur) : 0, i + 1 < n ? dot(cur, embeddings[i + 1]) : 0]
            // depth: how much more similar each side is to itself than across (TextTiling-like)
            let selfB45 = dot(before45, mean(lowerBound(u.start - 90), b45)), selfA45 = dot(after45, mean(a45, lowerBound(u.start + 90)))
            row.append((selfB45 + selfA45) / 2 - simB45A45)
            row.append(dot(before120, before240) / 2 + dot(after120, after240) / 2 - simB120A120)
            row.append(cur == nil ? 0 : 1)
            row += project(cur)
            let diff: [Float]? = { guard let a = after45, let b = before45 else { return nil }; return zip(a, b).map { 3 * ($0 - $1) } }()
            row += project(diff)
            dense.append(row)

            // Hashed n-grams of the opening words and neighbours (the benchmark prototype's scheme).
            var feats: [Int: Float] = [:]
            func put(_ name: String, _ value: Float) {
                let idx = Int(fnv1a(name) % UInt64(hashBuckets))
                feats[idx, default: 0] += value
            }
            let prev = i > 0 ? Array(units[i - 1].tokens.suffix(14)) : []
            let next = i + 1 < n ? Array(units[i + 1].tokens.prefix(18)) : []
            let current = u.tokens
            for (name, words, weight) in [("start", Array(current.prefix(12)), Float(1)), ("body", Array(current.prefix(35)), 0.15),
                                          ("prev", prev, 0.25), ("next", next, 0.25)] {
                let scale = weight / Float(max(1, Double(words.count) / 12).squareRoot())
                for g in 1...3 where words.count >= g {
                    for j in 0...(words.count - g) { put(name + ":" + words[j..<j + g].joined(separator: " "), scale) }
                }
            }
            for g in 1...4 where current.count >= g { put("prefix:" + current.prefix(g).joined(separator: " "), 1) }
            for (j, hit) in cues.enumerated() where hit { put("cue:\(j):position", 3 * frac); put("cue:\(j):position2", 3 * frac * frac) }
            sparse.append(feats)
        }
        return ChapterFeatures(audioSHA256: sha256, duration: dur, hashBuckets: hashBuckets, units: units, dense: dense, sparse: sparse)
    }

    public func write(to url: URL) throws {
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}
