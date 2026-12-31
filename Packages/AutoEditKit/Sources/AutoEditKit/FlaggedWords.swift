import Foundation

/// One entry of the private Flagged Words list: a term (one or more words) and optional
/// alternate spellings (the on-device transcriber often misspells names).
///
/// The list is private. It lives only in the app's container (`FlaggedWordList.defaultURL`)
/// and is never written into edits, review logs, labels or reports: flagged edits carry a
/// generic note, and the UI recomputes which term matched at display time.
public struct FlaggedTerm: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: UUID
    public var term: String
    public var variants: [String]
    public init(id: UUID = UUID(), term: String, variants: [String] = []) {
        self.id = id; self.term = term; self.variants = variants
    }

    /// Alternate spellings as typed in Settings: comma-separated.
    public var variantsText: String {
        get { variants.joined(separator: ", ") }
        set { variants = newValue.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
    }

    /// The term and its variants, each as normalized tokens (empty ones dropped).
    var patterns: [[String]] {
        ([term] + variants).map(FlaggedWordDetector.tokens).filter { !$0.isEmpty }
    }
}

/// The saved Flagged Words list (`Application Support/AutoEdit/FlaggedWords.json`; inside
/// the app's sandbox container when sandboxed). Never stored in a repo or a review file.
public struct FlaggedWordList: Codable, Sendable, Equatable {
    public var format = "autoedit-flagged-words"
    public var formatVersion = 1
    public var terms: [FlaggedTerm]
    public init(terms: [FlaggedTerm] = []) { self.terms = terms }

    /// Terms with at least one usable word.
    public var activeTerms: [FlaggedTerm] { terms.filter { !$0.patterns.isEmpty } }

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AutoEdit/FlaggedWords.json")
    }

    /// The list at `url` (empty if missing or unreadable).
    public static func load(from url: URL = defaultURL) -> FlaggedWordList {
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode(FlaggedWordList.self, from: data) else { return .init() }
        return list
    }

    public func save(to url: URL = defaultURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: url, options: .atomic)
    }
}

/// Finds words from the Flagged Words list in the two-track transcript. Pure: no I/O.
///
/// Tokens are lowercased with punctuation, diacritics and a possessive "'s" / "s'"
/// removed. A multi-word term matches contiguous tokens on one track (or the same
/// letters split or joined differently, e.g. "Mary Ann" / "Maryann"). Variants count as
/// extra terms. Close (fuzzy) matches are conservative: none under 5 letters, edit
/// distance 1 for 5-7 letters, 2 for 8 or more, and the first letter must agree.
public enum FlaggedWordDetector {
    public static let modelID = "flagged-words-v1"
    /// The only note a flagged edit carries (never the matched term).
    public static let note = "Flagged word"
    public static let closeNote = "close match"
    /// Padding around the matched words.
    public static let pad = 0.15

    public struct Match: Sendable, Equatable {
        public var track: Int
        /// Word indices into the track's transcript (inclusive).
        public var firstWord: Int, lastWord: Int
        public var start: Double, end: Double   // seconds (the words, unpadded)
        /// Index into the `terms` passed in (for display only; never persisted); -1 for a
        /// built-in swear word.
        public var termIndex: Int
        public var swear: Bool { termIndex < 0 }
        public var exact: Bool
        public var distance: Int
        /// 1 for exact; 1 - distance / letters for close matches.
        public var score: Float
        public var confident: Bool { exact }
    }

    /// One normalized token: lowercase, no diacritics, letters and digits only, possessive removed.
    public static func normalize(_ word: String) -> String {
        var t = word.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US"))
            .lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
        t = String(t.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "'" }.map(Character.init))
        while t.hasPrefix("'") { t.removeFirst() }
        if t.hasSuffix("'s") { t.removeLast(2) } else if t.hasSuffix("s'") { t.removeLast() }
        return t.replacingOccurrences(of: "'", with: "")
    }

    /// A phrase as normalized tokens (split on spaces and hyphens).
    public static func tokens(_ phrase: String) -> [String] {
        phrase.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "\u{2013}" || $0 == "\u{2014}" || $0 == "/" })
            .map { normalize(String($0)) }.filter { !$0.isEmpty }
    }

    /// Largest edit distance allowed for a term of `letters` letters.
    public static func allowedDistance(letters: Int) -> Int {
        letters < 5 ? 0 : (letters < 8 ? 1 : 2)
    }

    // MARK: Built-in swear words

    /// Note for a flag from the built-in list.
    public static let swearNote = "Flagged word (swear)"

    /// Main swear words: matched with common endings (-s, -ed, -er, -ing, -in', -y, doubled
    /// consonant), compounds ("-head", "-hole", "-show", ...) and a few fixed prefixes
    /// ("bull-", "mother-", "holy ..."). Exact tokens only, never close matches, so
    /// ordinary words like "class", "scrapped" or "cocktail" never hit.
    public static let swearStems = ["fuck", "shit", "bitch", "piss", "cunt", "twat", "wank", "crap"]
    static let swearEndings = ["", "s", "es", "ed", "er", "ers", "ing", "in", "y", "ty"]
    static let swearCompounds = ["head", "heads", "hole", "holes", "face", "faces", "bag", "bags", "wad", "wads",
                                 "wit", "wits", "show", "shows", "storm", "load", "loads", "ton", "tons", "stain", "fest"]
    static let swearPrefixes = ["", "mother", "bull", "horse", "dip", "ape", "bat", "cluster", "dumb", "holy", "chicken", "god"]
    /// Fixed forms (mild swears, compounds of short words, slurs): exact only.
    public static let swearWords = [
        "ass", "asses", "asshole", "assholes", "arse", "arsehole", "arseholes", "jackass", "dumbass", "smartass", "badass",
        "fatass", "dickhead", "dickheads", "damn", "damned", "damnit", "dammit", "goddamn", "goddamned", "goddamnit",
        "goddammit", "hell", "bastard", "bastards", "bollocks", "douchebag", "douchebags", "prick", "pricks",
        "nigger", "niggers", "nigga", "niggas", "faggot", "faggots", "fag", "fags", "retard", "retards", "retarded",
        "spic", "spics", "kike", "kikes", "tranny", "trannies", "dyke", "dykes",
    ]

    /// Every built-in swear token (normalized, no spaces).
    public static let commonSwearWords: Set<String> = {
        var out = Set(swearWords)
        for stem in swearStems {
            var forms = swearEndings.map { stem + $0 } + swearCompounds.map { stem + $0 }
            if let last = stem.last, !"aeiou".contains(last), !stem.hasSuffix(String(last) + String(last)) {
                forms += ["ed", "er", "ers", "ing", "in", "y"].map { stem + String(last) + $0 }   // shitty, crapper
            }
            for p in swearPrefixes { for f in forms { out.insert(p + f) } }
        }
        return out
    }()

    /// Every flagged-word match on every track, sorted by (track, start). Overlapping
    /// matches on one track are reduced to the best (exact first, then longer, your own
    /// terms before built-in swear words). `swearWords`: also match `commonSwearWords`
    /// (exact, one word or two said apart, e.g. "bull shit").
    public static func detect(tracks: [[TranscriptWord]], terms: [FlaggedTerm], swearWords: Bool = false) -> [Match] {
        var out: [Match] = []
        for (t, words) in tracks.enumerated() {
            // normalized tokens with their word index (one transcript word may hold several tokens)
            var tok: [(word: Int, text: String)] = []
            for (i, w) in words.enumerated() { for x in tokens(w.text) { tok.append((i, x)) } }
            guard !tok.isEmpty else { continue }
            var found: [Match] = []
            for (ti, term) in terms.enumerated() {
                for pattern in term.patterns {
                    let joined = pattern.joined()
                    let n = pattern.count
                    let maxDist = allowedDistance(letters: joined.count)
                    for i in tok.indices {
                        for size in max(1, n - 1)...(n + 1) where i + size <= tok.count {
                            let window = tok[i..<(i + size)]
                            let text = window.map(\.text).joined()
                            var dist = text == joined ? 0 : -1
                            if dist < 0 && size == n && maxDist > 0 && text.first == joined.first
                                && abs(text.count - joined.count) <= maxDist {
                                let d = levenshtein(text, joined, limit: maxDist)
                                if d <= maxDist { dist = d }
                            }
                            guard dist >= 0 else { continue }
                            let a = window.first!.word, b = window.last!.word
                            found.append(Match(track: t, firstWord: a, lastWord: b, start: words[a].start, end: words[b].end,
                                               termIndex: ti, exact: dist == 0, distance: dist,
                                               score: dist == 0 ? 1 : 1 - Float(dist) / Float(joined.count)))
                        }
                    }
                }
            }
            if swearWords {
                for i in tok.indices {
                    for size in 1...2 where i + size <= tok.count {
                        let window = tok[i..<(i + size)]
                        guard commonSwearWords.contains(window.map(\.text).joined()) else { continue }
                        let a = window.first!.word, b = window.last!.word
                        found.append(Match(track: t, firstWord: a, lastWord: b, start: words[a].start, end: words[b].end,
                                           termIndex: -1, exact: true, distance: 0, score: 1))
                    }
                }
            }
            // best first: exact, longer, earlier term (yours before swears); then drop anything overlapping a kept match
            func order(_ m: Match) -> Int { m.swear ? Int.max : m.termIndex }
            found.sort { ($0.exact ? 0 : 1, $0.distance, -($0.lastWord - $0.firstWord), order($0), $0.firstWord)
                       < ($1.exact ? 0 : 1, $1.distance, -($1.lastWord - $1.firstWord), order($1), $1.firstWord) }
            var kept: [Match] = []
            for m in found where !kept.contains(where: { m.firstWord <= $0.lastWord && $0.firstWord <= m.lastWord }) {
                kept.append(m)
            }
            out += kept.sorted { $0.start < $1.start }
        }
        return out
    }

    /// The generic note: "Flagged word (swear)" when only built-in swears matched, else
    /// "Flagged word", with ", close match" for a close match. Never the word itself.
    static func note(swear: Bool, close: Bool) -> String {
        swear ? swearNote : (close ? note + ", " + closeNote : note)
    }

    static func flags(swear: Bool, close: Bool, track: Int) -> [String] {
        [close ? "close" : "exact"] + (swear ? ["swear"] : []) + ["track\(track)"]
    }

    /// Edit distance, giving up (returning `limit + 1`) once every path exceeds `limit`.
    public static func levenshtein(_ a: String, _ b: String, limit: Int) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty || y.isEmpty { return max(x.count, y.count) }
        var prev = Array(0...y.count), cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            cur[0] = i
            var best = cur[0]
            for j in 1...y.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
                best = min(best, cur[j])
            }
            if best > limit { return limit + 1 }
            swap(&prev, &cur)
        }
        return prev[y.count]
    }

    /// The term (from the local list, or the built-in swear word heard) that a flagged
    /// edit's span matches, for display only. Recomputed from the transcript each time;
    /// nothing about the term is stored.
    public static func matchedTerm(for edit: ReviewEdit, rate: Double, transcript: Transcript, terms: [FlaggedTerm],
                                   swearWords: Bool = false) -> (term: String, heard: String, exact: Bool, swear: Bool)? {
        // The speaker: the edit's track, or, once it was cut from both tracks, the detected track.
        let flags = edit.proposal?.flags ?? []
        let speaker: Int?
        if case .track(let t) = edit.scope { speaker = t } else { speaker = flags.contains("track0") ? 0 : (flags.contains("track1") ? 1 : nil) }
        guard let t = speaker, t < transcript.tracks.count else { return nil }
        let s = Double(edit.startFrame) / rate, e = Double(edit.endFrame) / rate
        let words = transcript.tracks[t]
        let matches = detect(tracks: [words], terms: terms, swearWords: swearWords).filter { $0.start < e && $0.end > s }
        guard let m = matches.first(where: \.exact) ?? matches.first else { return nil }
        let heard = words[m.firstWord...m.lastWord].map { $0.text.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        return (m.swear ? tokens(heard).joined(separator: " ") : terms[m.termIndex].term, heard, m.exact, m.swear)
    }
}

extension ReviewEdit {
    /// A flagged-word edit: off (review only), on the track that spoke it, with a generic note.
    init(flagged m: FlaggedWordDetector.Match, start: Int64, end: Int64) {
        self.init(kind: .flaggedWord, scope: .track(m.track), startFrame: start, endFrame: end,
                  fadeFrames: 0, isEnabled: false, score: m.score, confident: m.exact,
                  note: FlaggedWordDetector.note(swear: m.swear, close: !m.exact))
        proposal = Proposal(modelID: FlaggedWordDetector.modelID, startFrame: start, endFrame: end,
                            coreStartFrame: nil, coreEndFrame: nil, enabled: false, context: "flagged", role: nil,
                            flags: FlaggedWordDetector.flags(swear: m.swear, close: !m.exact, track: m.track),
                            kind: Kind.flaggedWord.rawValue)
    }

    /// A detector-made flagged-word edit (whatever the user retagged it to).
    public var isDetectedFlag: Bool { proposal?.modelID == FlaggedWordDetector.modelID }
}

extension EditPlan {
    /// The track a restart/repeat edit belongs to (cuts carry it in their proposal flags).
    func speakerTrack(_ e: ReviewEdit) -> Int? {
        if case .track(let t) = e.scope { return t }
        if let f = e.proposal?.flags { return f.contains("track0") ? 0 : (f.contains("track1") ? 1 : nil) }
        return nil
    }

    /// Flagged-word edits and false starts/repeats overlapping `e` (same speaker), for
    /// tying a flag to the restart that would remove it.
    public func flaggedLinks(_ e: ReviewEdit) -> [ReviewEdit] {
        let restart: Set<ReviewEdit.Kind> = [.falseStart, .repeatPhrase]
        let wanted: Set<ReviewEdit.Kind> = e.kind == .flaggedWord ? restart : (restart.contains(e.kind) ? [.flaggedWord] : [])
        guard !wanted.isEmpty, let t = speakerTrack(e) else { return [] }
        return edits.filter { o in
            o.id != e.id && wanted.contains(o.kind) && speakerTrack(o) == t
                && o.startFrame < e.endFrame && e.startFrame < o.endFrame
        }
    }

    static let restartLinkNote = "contains a flagged word"
    static func insideNote(_ k: ReviewEdit.Kind) -> String { "inside a suggested \(k == .repeatPhrase ? "repeat" : "false start")" }

    /// Rewrite the link notes: a flagged edit inside a false start or repeat says so, and
    /// that restart says it contains a flagged word. Generic text only.
    public mutating func linkFlaggedWords() {
        linkFlaggedWords(preserving: [])
    }

    private mutating func linkFlaggedWords(preserving editIDs: Set<UUID>) {
        let suffixes = [Self.restartLinkNote, Self.insideNote(.falseStart), Self.insideNote(.repeatPhrase)]
        func strip(_ note: String) -> [String] {
            note.components(separatedBy: ", ").filter { !$0.isEmpty && !suffixes.contains($0) }
        }
        let snapshot = self
        for i in edits.indices {
            let e = edits[i]
            guard !editIDs.contains(e.id), [.flaggedWord, .falseStart, .repeatPhrase].contains(e.kind) else { continue }
            var parts = strip(e.note)
            let links = snapshot.flaggedLinks(e)
            if e.kind == .flaggedWord {
                for k in [ReviewEdit.Kind.falseStart, .repeatPhrase] where links.contains(where: { $0.kind == k }) {
                    parts.append(Self.insideNote(k))
                }
            } else if !links.isEmpty {
                parts.append(Self.restartLinkNote)
            }
            edits[i].note = parts.joined(separator: ", ")
        }
    }

    /// Flag every word from `terms` in the transcript for review (edits start off).
    /// Replaces earlier detector-made flagged edits; one whose range comes back again is
    /// kept as it was (your decision, adjustment or deletion stays). Edits you added stay.
    /// `swearWords`: also flag the built-in common swear words.
    /// `preservesDecidedEdits`: keep decisions and deletion records even if the flagged words no longer match.
    /// `preservingEditIDs`: keep specific earlier flags and exclude their matches before merging.
    public func applyingFlaggedWords(transcript: Transcript, terms: [FlaggedTerm], swearWords: Bool = false,
                                     preservesDecidedEdits: Bool = false,
                                     preservingEditIDs: Set<UUID> = [],
                                     reporting: ([ReviewEdit]) -> Void = { _ in }) -> EditPlan {
        func detectedTrack(_ proposal: ReviewEdit.Proposal) -> String? {
            proposal.flags.first { $0.hasPrefix("track") }
        }
        let preservedFlags = edits.filter {
            ($0.isDetectedFlag || $0.kind == .flaggedWord)
                && (preservingEditIDs.contains($0.id) || (preservesDecidedEdits && $0.decision != nil))
        }
        let preservedIDs = Set(preservedFlags.map(\.id))
        let decidedDeletions = preservesDecidedEdits ? deletedEdits.filter { $0.decision != nil } : []
        let preservedProposals = Dictionary(
            grouping: (preservedFlags + decidedDeletions).filter(\.isDetectedFlag).compactMap(\.proposal),
            by: detectedTrack
        )
        let rate = sampleRate
        var fresh: [ReviewEdit] = []
        let aligned = transcript.aligned(to: self)
        for m in FlaggedWordDetector.detect(tracks: aligned.tracks, terms: terms, swearWords: swearWords) {
            let s = Int64((max(0, m.start - FlaggedWordDetector.pad) * rate).rounded())
            let e = min(totalFrames, Int64(((m.end + FlaggedWordDetector.pad) * rate).rounded()))
            guard e > s else { continue }
            // Skip preserved matches before merging so they cannot become part of a new suggestion.
            if preservedProposals["track\(m.track)"]?.contains(where: { $0.startFrame <= s && e <= $0.endFrame }) == true {
                continue
            }
            // padded spans that touch on one track become one edit
            if let last = fresh.last, last.scope == .track(m.track), s <= last.endFrame {
                var merged = last
                merged.endFrame = max(last.endFrame, e)
                merged.proposal?.endFrame = merged.endFrame
                let old = merged.proposal?.flags ?? []
                let swear = old.contains("swear") && m.swear, close = old.contains("close") || !m.exact
                merged.confident = !close
                merged.note = FlaggedWordDetector.note(swear: swear, close: close)
                merged.proposal?.flags = FlaggedWordDetector.flags(swear: swear, close: close, track: m.track)
                merged.score = min(merged.score ?? 1, m.score)
                fresh[fresh.count - 1] = merged
                continue
            }
            fresh.append(ReviewEdit(flagged: m, start: s, end: e))
        }
        reporting(fresh)
        // Keyed by the speaker the detector found (kept in the proposal), not the edit's scope: an
        // edit turned into a both-track cut is still the same flag, and must not be replaced by
        // a fresh, disabled suggestion that would bring the audio back.
        func key(_ e: ReviewEdit) -> String {
            let track = e.proposal.flatMap(detectedTrack) ?? "\(e.scope)"
            return "\(track)-\(e.proposal?.startFrame ?? -1)-\(e.proposal?.endFrame ?? -1)"
        }
        let oldLive = Dictionary(edits.filter(\.isDetectedFlag).map { (key($0), $0) }, uniquingKeysWith: { a, _ in a })
        let oldDeleted = Set(deletedEdits.filter(\.isDetectedFlag).map(key))
        let freshKeys = Set(fresh.map(key))
        var p = self
        p.edits.removeAll { $0.isDetectedFlag && !preservedIDs.contains($0.id) && !freshKeys.contains(key($0)) }
        p.deletedEdits.removeAll {
            $0.isDetectedFlag && !(preservesDecidedEdits && $0.decision != nil) && !freshKeys.contains(key($0))
        }
        p.edits += fresh.filter { oldLive[key($0)] == nil && !oldDeleted.contains(key($0)) }
        p.edits.sort { $0.startFrame < $1.startFrame }
        p.linkFlaggedWords(preserving: preservedIDs)
        p.updateSegments()
        return p
    }

    /// Remove the detector's flagged-word edits (ones you added stay).
    public func clearingFlaggedWords() -> EditPlan {
        var p = self
        p.edits.removeAll { $0.isDetectedFlag && $0.kind == .flaggedWord }
        p.linkFlaggedWords()
        p.updateSegments()
        return p
    }
}
