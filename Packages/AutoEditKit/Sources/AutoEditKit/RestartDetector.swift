import Foundation

/// Restart (false start) and repeat suggestions from per-track word timings.
/// Port of `restarts/detect.py` (the reference; keep the two in step).
///
/// Only a speaker's own words are compared:
/// - repeat: 1-4 words said twice in a row ("the the", "I think, I think"); the first
///   copy, and any filler or pause before the second, is removed.
/// - restart: an abandoned start followed by a restart that begins with the same
///   word(s) ("we were, we decided"), with a break between them (a pause, a filler,
///   a dash/ellipsis; a comma only for short fragments); the abandoned part is removed.
///
/// Each removal runs from just before the onset of the removed words to just before
/// the onset of the kept words, so the pause before the removed words survives and
/// the hesitation pause goes. Onsets come from the track's 10 ms peak levels near the
/// transcript times: the longest quiet stretch (below the 2% gate) between the
/// previous word's end and the word, else the nearest earlier quiet run of at least
/// three frames, else the quietest frame. Up to `lead` of that quiet is kept before
/// each onset (room for the seam fade).
public struct RestartDetector: Sendable {
    public struct Params: Codable, Sendable, Equatable {
        public var threshold: Float = 0.02
        public var maxRepeatWords = 4
        public var maxGap = 1.0
        public var maxRemoved = 3.0
        public var maxFragmentWords = 5
        public var minRestartGap = 0.25
        public var lead = 0.12
        public var search = 0.25
        public var otherLoud = 0.05
        public var confidentQuiet = 8
        public var confidentMax = 1.5
        public init() {}
    }

    public struct Proposal: Codable, Sendable, Equatable {
        public var kind: ReviewEdit.Kind     // .repeatPhrase or .falseStart
        public var track: Int
        public var both: Bool                // cut both tracks (the other host is quiet)
        public var start: Double, end: Double  // seconds
        public var confident: Bool
        public var words: Int                // removed words (fillers included)
        public var matched: Int              // words matched between removed and kept parts
        public var first: Int, kept: Int     // word indices: first removed, first kept
        public var flags: [String]
    }

    public static let fps = 100
    public static let modelID = "restarts-v1"
    public var params: Params
    public init(params: Params = .init()) { self.params = params }

    static let fillers: Set<String> = ["um", "uh", "uhm", "umm", "uhh", "er", "erm", "ah", "hmm", "mm", "hm"]
    static let legitDoubles: Set<String> = [
        "had", "that", "is", "do", "very", "really", "no", "yeah", "yes", "yep", "okay", "ok", "right", "bye",
        "ha", "blah", "mmhmm", "uhhuh", "well", "so", "now", "go", "knock", "far", "more", "over", "again",
        "long", "many", "much", "too", "hey", "oh", "wow", "cool", "nice", "sure", "true", "exactly", "totally",
    ]
    static let stumbleWords: Set<String> = [
        "i", "the", "a", "an", "and", "to", "we", "it", "it's", "you", "but", "in", "of", "my", "this", "there",
        "they", "he", "she", "if", "for", "on", "with", "what", "when", "where", "how", "was", "are", "be", "i'm",
        "we're", "they're", "you're", "there's", "that's", "at", "or", "as", "from", "by", "our", "your", "their",
        "his", "her", "its", "about", "like", "because", "just", "can", "will", "would", "could", "should", "have",
        "has", "not", "all", "some", "one", "these", "those", "who", "which", "then", "than", "into", "were", "did",
    ]
    static let weakStarts: Set<String> = ["and", "but", "or", "so", "because", "like", "then", "just", "as", "you", "know",
                                          "mean", "well", "yeah", "okay", "right", "oh", "now"]
    static let discourse: [(String, String)] = [("you", "know"), ("i", "mean"), ("kind", "of"), ("sort", "of")]

    /// Lowercase, curly apostrophes straightened, everything but letters, digits, `_`
    /// and `'` dropped, outer apostrophes trimmed (Python `[^\w']`).
    public static func norm(_ text: String) -> String {
        let t = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        var s = String(t.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "'" }.map(Character.init))
        while s.hasPrefix("'") { s.removeFirst() }
        while s.hasSuffix("'") { s.removeLast() }
        return s
    }

    static func hardBreak(_ text: String) -> Bool {
        text.contains("\u{2014}") || text.contains("\u{2013}") || text.contains("--") || text.hasSuffix("-")
            || text.contains("...") || text.contains("\u{2026}")
    }

    /// 10 ms peak |x| of a whole track.
    public static func peaks(_ samples: [Float], rate: Double) -> [Float] {
        EditRules.peaks(samples, first: 0, length: samples.count, rate: rate)
    }

    @inline(__always) static func frame(_ seconds: Double) -> Int { pyRound(seconds * Double(fps)) }

    struct Match { var kind: ReviewEdit.Kind; var first: Int; var kept: Int; var matched: Int; var flags: [String] }

    func candidates(_ words: [TranscriptWord]) -> [Match] {
        let p = params
        var tok: [(index: Int, text: String)] = []
        for (i, w) in words.enumerated() {
            let n = Self.norm(w.text)
            if !n.isEmpty && !Self.fillers.contains(n) { tok.append((i, n)) }
        }
        func gap(_ i: Int, _ j: Int) -> Double { words[j].start - words[i].end }
        func contiguous(_ a: Int, _ b: Int) -> Bool {
            a >= b || (a..<b).allSatisfy { gap(tok[$0].index, tok[$0 + 1].index) <= p.maxGap }
        }
        func isDiscourse(_ i: Int) -> Bool {
            i + 1 < tok.count && Self.discourse.contains { $0.0 == tok[i].text && $0.1 == tok[i + 1].text }
        }
        var found: [Match] = []
        var i = 0
        while i < tok.count {
            var hit: Match?
            for n in stride(from: p.maxRepeatWords, through: 1, by: -1) {
                guard i + 2 * n <= tok.count else { continue }
                guard (0..<n).allSatisfy({ tok[i + $0].text == tok[i + n + $0].text }) else { continue }
                if n == 1 && Self.legitDoubles.contains(tok[i].text) { continue }
                if n == 2 && isDiscourse(i) { continue }
                let first = tok[i].index, kept = tok[i + n].index
                if words[kept].start - words[first].start > p.maxRemoved { continue }
                if !contiguous(i, i + n) { continue }
                let flags = n >= 2 || Self.stumbleWords.contains(tok[i].text) ? [] : ["uncommon_double"]
                hit = Match(kind: .repeatPhrase, first: first, kept: kept, matched: n, flags: flags)
                break
            }
            if hit == nil {
                var j = i + 2
                while j < min(tok.count, i + 1 + p.maxFragmentWords) {
                    defer { j += 1 }
                    guard tok[j].text == tok[i].text else { continue }
                    let first = tok[i].index, kept = tok[j].index, last = tok[j - 1].index
                    if words[kept].start - words[first].start > p.maxRemoved { break }
                    if !contiguous(i, j) { break }
                    var m = 1
                    while j + m < tok.count && i + m < j && tok[i + m].text == tok[j + m].text { m += 1 }
                    if m == j - i { continue }
                    if isDiscourse(i) || (m == 1 && Self.weakStarts.contains(tok[i].text)) { continue }
                    let g = gap(last, kept)
                    let filler = kept - last > 1
                    let text = words[last].text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let hard = Self.hardBreak(text)
                    let comma = text.hasSuffix(",") && (m >= 2 || j - i <= 3)
                    guard g >= p.minRestartGap || filler || hard || comma else { continue }
                    hit = Match(kind: .falseStart, first: first, kept: kept, matched: m, flags: m == 1 ? ["one_word_match"] : [])
                    break
                }
            }
            guard let h = hit else { i += 1; continue }
            found.append(h)
            i = tok.firstIndex { $0.index == h.kept }!
        }
        return found
    }

    /// Cut point (10 ms frame) just before word `k`, quiet frames and whether the search extended back.
    func boundary(_ words: [TranscriptWord], _ k: Int, peaks: [Float], loud: [Bool], searchEarlier: Bool = true) -> (frame: Int, quiet: Int, extended: Bool) {
        let n = peaks.count
        let s = words[k].start, e = words[k].end
        let a = k > 0 ? words[k - 1].end : s - 0.3
        let lo = max(0, Self.frame(min(a, s) - 0.05))
        let hi = min(n, Self.frame(min(max(s, a) + params.search, max(e - 0.03, s))) + 1)
        if hi > lo {
            var bestStart = -1, bestLen = 0, run = -1
            for f in lo...hi {
                let quiet = f < hi && !loud[f]
                if quiet && run < 0 { run = f } else if !quiet && run >= 0 {
                    if f - run >= bestLen { bestStart = run; bestLen = f - run }
                    run = -1
                }
            }
            if bestLen > 0 {
                return (bestStart + bestLen - min(Self.frame(params.lead), bestLen / 2), bestLen, false)
            }
        }
        // A late transcript onset can hide a pause just before the original window.
        if searchEarlier {
            let midpoint = k > 0 ? (words[k - 1].start + a) / 2 : 0
            let position = max(s - params.search, midpoint) * Double(Self.fps)
            let nearest = position.rounded()
            // Allow for roundoff at an integral frame without including fractional frames.
            let earlierLo = max(0, Int(abs(position - nearest) <= position.ulp * 4 ? nearest : position.rounded(.up)))
            var end = min(lo, n)
            while end > earlierLo {
                if loud[end - 1] { end -= 1; continue }
                var start = end - 1
                while start > earlierLo && !loud[start - 1] { start -= 1 }
                let length = end - start
                if length >= 3 {
                    return (end - min(Self.frame(params.lead), length / 2), length, true)
                }
                end = start
            }
        }
        guard hi > lo else { return (min(max(0, Self.frame(s)), n), 0, false) }
        var m = lo
        for f in lo..<hi where peaks[f] < peaks[m] { m = f }
        return (m, 0, false)
    }

    /// Proposals for both tracks, sorted by start. `peaks`: 10 ms peak |x| per track.
    public func detect(tracks: [[TranscriptWord]], peaks: [[Float]]) -> [Proposal] {
        let louds = peaks.map { $0.map { $0 >= params.threshold } }
        var out: [Proposal] = []
        var originals: [Proposal] = []
        for (t, words) in tracks.enumerated() where t < 2 {
            let other = louds[1 - t]
            for m in candidates(words) {
                func proposal(_ start: (frame: Int, quiet: Int, extended: Bool),
                              _ end: (frame: Int, quiet: Int, extended: Bool)) -> Proposal? {
                    let (a, qa, extendedStart) = start, (b, qb, extendedEnd) = end
                    guard b - a >= 6 else { return nil }
                    var flags = m.flags
                    if qa == 0 { flags.append("no_quiet_start") }
                    if qb == 0 { flags.append("no_quiet_end") }
                    let hiOther = min(b, other.count)
                    let busy = hiOther > a ? Double(other[a..<hiOther].filter { $0 }.count) / Double(hiOther - a) : 0
                    let both = busy <= params.otherLoud
                    if !both { flags.append("other_host_speech") }
                    let confident = m.kind == .repeatPhrase && !flags.contains("uncommon_double") && both
                        && !extendedStart && !extendedEnd
                        && min(qa, qb) >= params.confidentQuiet && Double(b - a) / Double(Self.fps) <= params.confidentMax
                    return Proposal(kind: m.kind, track: t, both: both, start: Double(a) / Double(Self.fps),
                                    end: Double(b) / Double(Self.fps), confident: confident, words: m.kept - m.first,
                                    matched: m.matched, first: m.first, kept: m.kept, flags: flags)
                }
                let start = boundary(words, m.first, peaks: peaks[t], loud: louds[t])
                let end = boundary(words, m.kept, peaks: peaks[t], loud: louds[t])
                let recovered = proposal(start, end)
                if let recovered { out.append(recovered) }
                if start.extended || end.extended {
                    let originalStart = start.extended ? boundary(words, m.first, peaks: peaks[t], loud: louds[t], searchEarlier: false) : start
                    let originalEnd = end.extended ? boundary(words, m.kept, peaks: peaks[t], loud: louds[t], searchEarlier: false) : end
                    if let original = proposal(originalStart, originalEnd) { originals.append(original) }
                } else if let recovered {
                    originals.append(recovered)
                }
            }
        }
        // stable sort by (start, track), like Python's sorted
        func sorted(_ props: [Proposal]) -> [Proposal] {
            let order = props.indices.sorted { (props[$0].start, props[$0].track, $0) < (props[$1].start, props[$1].track, $1) }
            return order.map { props[$0] }
        }
        // Every surviving member must retain the confidence of its original merged group,
        // even if another member was shortened below the minimum cut length.
        var eligible = [Set<Int>(), Set<Int>()]
        _ = Self.merge(sorted(originals)) { group, members in
            if group.confident {
                for member in members { eligible[member.track].insert(member.first) }
            }
        }
        for i in out.indices {
            out[i].confident = out[i].confident && eligible[out[i].track].contains(out[i].first)
        }
        return Self.merge(sorted(out))
    }

    /// Touching or overlapping proposals on one track become one ("I I I").
    static func merge(_ props: [Proposal], onGroup: (Proposal, ArraySlice<Proposal>) -> Void = { _, _ in }) -> [Proposal] {
        var out: [Proposal] = []
        var groupStart = 0
        for (i, x) in props.enumerated() {
            if var y = out.last, y.track == x.track, x.start <= y.end + 0.01 {
                y.end = max(y.end, x.end)
                y.words = x.kept - y.first
                y.kept = x.kept
                y.matched = max(y.matched, x.matched)
                y.confident = y.confident && x.confident
                y.flags = Array(Set(y.flags).union(x.flags)).sorted()
                if x.kind == .falseStart { y.kind = .falseStart }
                if !x.both { y.both = false }
                out[out.count - 1] = y
            } else {
                if let y = out.last { onGroup(y, props[groupStart..<i]) }
                groupStart = i
                out.append(x)
            }
        }
        if let y = out.last { onGroup(y, props[groupStart...]) }
        return out
    }
}

extension ReviewEdit {
    /// A reviewable edit from a restart/repeat proposal at the plan's sample rate.
    public init(_ p: RestartDetector.Proposal, rate: Double) {
        let start = Int64((p.start * rate).rounded()), end = Int64((p.end * rate).rounded())
        var notes: [String] = [p.kind == .repeatPhrase ? (p.matched == 1 ? "word said twice" : "\(p.matched) words said twice")
                                                       : "restarted after \(p.words) word\(p.words == 1 ? "" : "s")"]
        if !p.both { notes.append("other host talking (mute)") }
        if p.flags.contains("no_quiet_start") || p.flags.contains("no_quiet_end") { notes.append("no pause at an edge") }
        if notes.count == 1 && p.confident { notes.append("clear") }
        let fade = min(Int64((0.01 * rate).rounded()), (end - start) / 4)
        // Restart/repeat suggestions always start off; the user reviews them.
        // `confident` still marks the clearest cases in the list.
        self.init(kind: p.kind, scope: p.both ? .both : .track(p.track), startFrame: start, endFrame: end,
                  fadeFrames: fade, isEnabled: false, score: nil, confident: p.confident,
                  note: notes.joined(separator: ", "))
        proposal = Proposal(modelID: RestartDetector.modelID, startFrame: start, endFrame: end,
                            coreStartFrame: nil, coreEndFrame: nil, enabled: false,
                            context: p.kind == .repeatPhrase ? "repeat" : "restart", role: nil,
                            flags: p.flags + ["track\(p.track)"], kind: p.kind.rawValue)
    }
}
