import Foundation
import FoundationModels

/// Suggests episode titles from a transcript, entirely on device.
///
/// 1. `TitleCandidates` lists every short phrase that was actually said.
/// 2. `TitleRanker` (a trained logistic scorer) orders them and keeps a diverse shortlist
///    of phrases that pass `TitleGrounding` (said, word for word, at their stated range).
/// 3. Optionally (off by default; it measured worse) the on-device language model reorders the shortlist (it can only pick
///    from it, so it never invents words). If the model is unavailable or refuses,
///    the ranker's order is used.
public struct TitleSuggester: Sendable {
    public struct Suggestion: Sendable, Equatable, Codable {
        /// Title-cased display text.
        public var text: String
        /// The phrase as spoken.
        public var spoken: String
        /// Where it was first said: start of its first word (seconds into the episode).
        public var time: Double
        /// End of its last word at that same occurrence (v1 label files have none: `time`).
        public var end: Double
        public var score: Double
        public init(text: String, spoken: String, time: Double, end: Double? = nil, score: Double) {
            self.text = text; self.spoken = spoken; self.time = time; self.end = end ?? time; self.score = score
        }
        /// Same as `time`.
        public var start: Double { time }

        enum CodingKeys: String, CodingKey { case text, spoken, time, end, score }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            text = try c.decode(String.self, forKey: .text)
            spoken = try c.decode(String.self, forKey: .spoken)
            time = try c.decode(Double.self, forKey: .time)
            end = try c.decodeIfPresent(Double.self, forKey: .end) ?? time
            score = try c.decode(Double.self, forKey: .score)
        }
    }

    public enum Source: String, Sendable, Codable { case ranker, languageModel }

    public struct Result: Sendable {
        public var suggestions: [Suggestion]
        public var source: Source
        public var note: String?
    }

    public var count = 5
    public var shortlist = 15
    /// Show the model the sentence each phrase came from.
    public var modelSeesContext = false
    /// How many of the ranker's top picks stay first; the model orders the rest of the shortlist.
    public var rankerKeeps = 0
    public var ranker: TitleRanker
    public var rarity: TitleWordRarity
    public var style: TitleStyle
    public var shape: TitleShape

    public init(count: Int = 5, shortlist: Int = 15, ranker: TitleRanker = .default, rarity: TitleWordRarity = .shared,
                style: TitleStyle = .shared, shape: TitleShape = .default) {
        self.count = count; self.shortlist = shortlist; self.ranker = ranker; self.rarity = rarity; self.style = style
        self.shape = shape
    }

    /// Ranker-only suggestions (fast, deterministic).
    public func rank(_ transcript: TitleTranscript, limit: Int? = nil) -> [Suggestion] {
        shortlisted(transcript, limit: limit ?? count).map(Self.suggestion)
    }

    func shortlisted(_ transcript: TitleTranscript, limit: Int) -> [TitleRanker.Scored] {
        let ranked = ranker.rank(TitleCandidates.extract(from: transcript, rarity: rarity, style: style, shape: shape))
        // Enforced, not assumed: anything whose words are not at its stated range is dropped.
        let isGrounded = { (s: TitleRanker.Scored) in TitleGrounding.isGrounded(Self.suggestion(s), in: transcript) }
        return TitleRanker.diverse(ranked.lazy.filter(isGrounded), count: limit, rarity: rarity, pool: ranked, accept: isGrounded)
    }

    /// `useLanguageModel` is off by default: in cross-validation the model's reordering
    /// lowered both top-1 and top-5 hit rates (see plans/reports/titles-v1.md).
    public func suggest(from transcript: TitleTranscript, useLanguageModel: Bool = false) async -> Result {
        let scored = shortlisted(transcript, limit: max(count, shortlist))
        let short = scored.map(Self.suggestion)
        guard useLanguageModel, short.count > count else {
            return Result(suggestions: Array(short.prefix(count)), source: .ranker, note: nil)
        }
        if #available(macOS 26.0, iOS 26.0, *) {
            do {
                let keep = min(rankerKeeps, count)
                let rest = Array(short.indices.dropFirst(keep))
                let order = try await TitleModelPicker.pick(from: rest.map { short[$0].spoken }, count: count - keep,
                                                           contexts: modelSeesContext ? rest.map { scored[$0].candidate.context } : nil)
                var picked = Array(short.prefix(keep)) + order.map { short[rest[$0]] }
                for s in short where picked.count < count && !picked.contains(s) { picked.append(s) }
                return Result(suggestions: Array(picked.prefix(count)), source: .languageModel, note: nil)
            } catch {
                return Result(suggestions: Array(short.prefix(count)), source: .ranker, note: error.localizedDescription)
            }
        }
        return Result(suggestions: Array(short.prefix(count)), source: .ranker, note: "language model needs macOS 26")
    }

    static func suggestion(_ s: TitleRanker.Scored) -> Suggestion {
        let span = s.candidate.spans.first
        return Suggestion(text: titleCase(s.candidate.text), spoken: s.candidate.text,
                          time: span?.start ?? s.candidate.occurrences.first ?? 0, end: span?.end, score: s.score)
    }

    static let minor: Set<String> = ["a", "an", "the", "and", "or", "but", "of", "to", "in", "on", "at", "for", "by", "as", "vs"]

    /// "mummy cheese" -> "Mummy Cheese"; minor words stay lowercase except first and last.
    public static func titleCase(_ text: String) -> String {
        let words = text.split(separator: " ").map(String.init)
        return words.enumerated().map { i, w in
            let lower = w.lowercased()
            if i > 0 && i < words.count - 1 && minor.contains(lower) { return lower }
            if w == "i" { return "I" }
            if w.dropFirst().contains(where: \.isUppercase) { return w }  // keep "iPhone", "AWS"
            return w.prefix(1).uppercased() + w.dropFirst()
        }.joined(separator: " ")
    }
}

/// Asks the on-device language model to choose the best titles from a shortlist of spoken phrases.
@available(macOS 26.0, iOS 26.0, *)
enum TitleModelPicker {
    @Generable
    struct Picks {
        @Guide(description: "Numbers of the phrases that make the best episode titles, best first")
        var numbers: [Int]
    }

    static let examples = [
        // Published titles from outside the dev and held-out episodes (see title_model/split.json).
        "Malicious Beaver", "Two Goats", "Infinite Box", "Splitting Nachos", "Disable the Off Switch",
        "Follow the Crows", "Terrifying Clown", "Bee In My Bonnet", "A Burger Too Far", "Stepped On By Dinosaurs",
    ]

    enum Failure: Error, LocalizedError {
        case unavailable(String), empty
        var errorDescription: String? {
            switch self {
            case .unavailable(let why): return "On-device model unavailable (\(why))"
            case .empty: return "On-device model returned no usable picks"
            }
        }
    }

    static func pick(from phrases: [String], count: Int, contexts: [String]? = nil) async throws -> [Int] {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else { throw Failure.unavailable("\(model.availability)") }
        let session = LanguageModelSession(model: model, instructions: """
            You help name episodes of a casual, funny two-host tech and security podcast. \
            Episode titles are short, quirky phrases that one of the hosts actually said, \
            for example: \(examples.joined(separator: "; ")).
            """)
        let list = phrases.enumerated().map { i, p in
            if let contexts { return "\(i + 1). \(p)  (said in: \"\(contexts[i])\")" }
            return "\(i + 1). \(p)"
        }.joined(separator: "\n")
        let prompt = """
            These phrases were said in this week's episode:
            \(list)
            Pick the \(count) that would make the best episode titles: memorable, specific and funny, \
            not generic filler. Answer with their numbers, best first.
            """
        let response = try await session.respond(to: prompt, generating: Picks.self,
                                                 options: GenerationOptions(samplingMode: .greedy))
        var seen: Set<Int> = []
        let order = response.content.numbers.compactMap { n -> Int? in
            let i = n - 1
            guard phrases.indices.contains(i), seen.insert(i).inserted else { return nil }
            return i
        }
        if order.isEmpty { throw Failure.empty }
        return order
    }
}
