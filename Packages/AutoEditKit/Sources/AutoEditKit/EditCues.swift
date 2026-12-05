import Foundation

/// Spoken edit cues ("edit that out", "let me start over"): a host asks for the last bit
/// to be cut. Optional and small: many hosts don't use a fixed phrase,
/// so the list starts **empty**; Settings shows the built-in examples and
/// lets you add them or your own.
///
/// Saved like Flagged Words, in `Application Support/AutoEdit/EditCues.json`.
public struct EditCueList: Codable, Sendable, Equatable {
    public var format = "autoedit-edit-cues"
    public var formatVersion = 1
    public var phrases: [String]
    public init(phrases: [String] = []) { self.phrases = phrases }

    /// Phrases with at least one word, as normalized tokens.
    public var patterns: [[String]] { phrases.map(FlaggedWordDetector.tokens).filter { !$0.isEmpty } }

    /// Built-in examples (shown in Settings; none enabled by default).
    public static let examplesJSON = """
    ["edit that out", "cut that", "let me start over", "let me redo that", "take two", "strike that",
     "scratch that", "don't use that", "can we restart"]
    """
    public static var examples: [String] {
        (try? JSONDecoder().decode([String].self, from: Data(examplesJSON.utf8))) ?? []
    }

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AutoEdit/EditCues.json")
    }

    /// The list at `url` (empty if missing or unreadable).
    public static func load(from url: URL = defaultURL) -> EditCueList {
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode(EditCueList.self, from: data) else { return .init() }
        return list
    }

    public func save(to url: URL = defaultURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: url, options: .atomic)
    }
}

/// Finds edit cues in the transcript and proposes a cut from the likely start of the
/// botched part through the end of the cue. Pure: no I/O.
///
/// The start is the latest of: the start of a long restart that ends at the cue, or the
/// first word after the last long pause (`pause`) on the speaker's track within
/// `lookBack` seconds. If neither is found the start falls `fallback` seconds back and
/// the proposal is marked "check start".
public enum EditCueDetector {
    public static let modelID = "edit-cues-v1"
    public struct Params: Sendable, Equatable {
        public var pause = 1.0
        public var lookBack = 30.0
        public var fallback = 10.0
        public var maxSpan = 30.0
        public init() {}
    }

    public struct Match: Sendable, Equatable {
        public var track: Int
        public var cueFirst: Int, cueLast: Int   // word indices of the cue (inclusive)
        public var startWord: Int                // first word of the proposed cut
        public var start: Double, end: Double    // seconds: start of the cut, end of the cue
        public var checkStart: Bool
    }

    public static func detect(tracks: [[TranscriptWord]], patterns: [[String]], restartStarts: [(track: Int, start: Double, end: Double)] = [],
                              params p: Params = .init()) -> [Match] {
        guard !patterns.isEmpty else { return [] }
        var out: [Match] = []
        for (t, words) in tracks.enumerated() where t < 2 {
            let toks = words.map { FlaggedWordDetector.normalize($0.text) }
            var i = 0
            while i < toks.count {
                // the longest phrase that matches here, so "cut that out" wins over "cut that"
                guard let pat = patterns.filter({ pat in
                    i + pat.count <= toks.count && zip(pat, toks[i..<(i + pat.count)]).allSatisfy { $0 == $1 }
                }).max(by: { $0.count < $1.count }) else { i += 1; continue }
                let last = i + pat.count - 1
                let cueStart = words[i].start
                // the latest long pause before the cue (the botched part starts after it)
                var startWord: Int? = nil
                var k = i - 1
                while k > 0 && cueStart - words[k].start <= p.lookBack {
                    if words[k].start - words[k - 1].end >= p.pause { startWord = k; break }
                    k -= 1
                }
                var start = startWord.map { words[$0].start }
                var check = startWord == nil
                // a long restart ending at the cue: its start is a better guess
                if let r = restartStarts.filter({ $0.track == t && abs($0.end - cueStart) < 1.5 && $0.start < cueStart })
                    .min(by: { $0.start < $1.start }) {
                    start = min(start ?? r.start, r.start)
                    check = false
                }
                if start == nil {
                    start = max(0, cueStart - p.fallback)
                    startWord = words.firstIndex { $0.start >= start! } ?? i
                }
                if cueStart - start! > p.maxSpan { start = cueStart - p.maxSpan; check = true }
                let sw = words.firstIndex { $0.start >= start! - 1e-6 } ?? i
                out.append(Match(track: t, cueFirst: i, cueLast: last, startWord: sw, start: start!,
                                 end: words[last].end, checkStart: check))
                i = last + 1
            }
        }
        return out.sorted { ($0.start, $0.track) < ($1.start, $1.track) }
    }
}
