import AutoEditTitles
import Foundation
import FoundationModels
import NaturalLanguage
import Observation

/// Short, grounded chapter titles from the edited transcript.
public enum ChapterTitleGenerator {
    public typealias Generate = @Sendable (String) async throws -> String
    public static let instructions = """
        You name chapters of a casual, funny tech podcast. A chapter title works like a tiny episode title:
        1 to 4 words, usually 2 or 3, memorable and easy to say. Prefer a vivid or funny phrase the hosts
        actually said, or the plain name of the thing. Never write a headline, a sentence or a summary.
        Examples of good titles: Zero Click; Moon Potato; Bad TLS; Doom on DNS; Exploding Cells;
        Throw Away the Key; Lunar Impact; Faster Chrome.
        """

    public static let onDevice: Generate = { prompt in
        guard #available(macOS 26.0, iOS 26.0, *) else {
            throw UnavailableModel()
        }
        let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
        guard case .available = model.availability else {
            throw ArticleTitleSummarizer.Failure.unavailable("\(model.availability)")
        }
        let session = LanguageModelSession(model: model, instructions: instructions)
        let response = try await session.respond(to: prompt, options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 120))
        return response.content
    }

    private struct UnavailableModel: Error {}

    /// Sample the beginning, middle and end when the chapter exceeds the prompt budget.
    static func excerpt(_ text: String, limit: Int = 5_200) -> String {
        guard text.count > limit else { return text }
        let size = (limit - 6) / 3
        let middle = text.index(text.startIndex, offsetBy: (text.count - size) / 2)
        return [String(text.prefix(size)), String(text[middle...].prefix(size)), String(text.suffix(size))].joined(separator: "\n…\n")
    }

    private static let fillers: Set<String> = [
        "um", "uh", "mhm", "mm", "mmm", "hmm", "ah", "er", "erm", "uhm", "umm", "uhh", "oh", "ooh", "aah",
        "huh", "yeah", "yep", "nope", "okay", "ok", "wow", "well"
    ]

    static func clean(_ answer: String) -> String {
        let wrappers = CharacterSet(charactersIn: "\"'“”‘’*()[]{},!?;:…")
        var cleaned = answer.trimmingCharacters(in: .whitespacesAndNewlines.union(wrappers))
            .replacingOccurrences(of: #"^\s*(?:\(?\d+\s*[.)\-:]\s+|[-*•]+\s+)"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(wrappers))
        let trailing = wrappers.union(.whitespacesAndNewlines).union(CharacterSet(charactersIn: "."))
        while let last = cleaned.last, last.unicodeScalars.allSatisfy({ trailing.contains($0) }) { cleaned.removeLast() }
        return cleaned.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    // Keep punctuation inside identifiers (7-Zip, 3.5, .NET) and language names (C++, C#).
    private static let identifierPattern = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])\.?[\p{L}\p{N}]+(?:[.'’\-][\p{L}\p{N}]+)*(?:\++|#)?"#)

    private static func keys(_ text: String) -> [String] {
        let lower = text.lowercased().precomposedStringWithCanonicalMapping
        return identifierPattern.matches(in: lower, range: NSRange(lower.startIndex..., in: lower)).compactMap { match in
            Range(match.range, in: lower).map {
                String(lower[$0]).replacingOccurrences(of: "’", with: "'")
            }
        }
    }

    static func identity(_ text: String) -> String { keys(text).joined(separator: " ") }

    // These spellings can be content words as well as contractions with the apostrophe dropped.
    private static let ambiguousEdges: Set<String> = ["id", "im", "ill", "hell", "shell", "shed", "wed", "were", "its", "lets", "cant", "wont"]

    private static func hasFillerOrInterjection(_ text: String) -> Bool {
        if ChapterText.tokens(text).contains(where: { fillers.contains(TitleCandidates.normalize($0)) }) { return true }
        let lower = text.lowercased()
        guard !lower.isEmpty else { return false }
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = lower
        let lastStart = lower.lastIndex(of: " ").map { lower.index(after: $0) } ?? lower.startIndex
        return [lower.startIndex, lastStart].contains { index in
            let tags = tagger.tagHypotheses(at: index, unit: .word, scheme: .lexicalClass, maximumCount: 1).0
            return tags[NLTag.interjection.rawValue, default: 0] > 0.8
        }
    }

    private static func shaped(_ text: String) -> Bool {
        let tokens = ChapterText.tokens(text)
        let words = tokens.map { TitleCandidates.normalize($0) }
        guard (1...4).contains(ArticleTitleShortener.wordCount(text)), (1...4).contains(keys(text).count),
              let first = words.first, let last = words.last,
              words.allSatisfy({ !fillers.contains($0) }),
              !["a", "an", "the"].contains(first) else { return false }

        let tagger = NLTagger(tagSchemes: [.lexicalClass, .lemma])
        // Keep the original case for lexical classification of ambiguous edges such as ID.
        tagger.string = ambiguousEdges.contains(first) || ambiguousEdges.contains(last) ? text : text.lowercased()
        guard let tagged = tagger.string else { return true }
        let hypotheses = tagger.tagHypotheses(at: tagged.startIndex, unit: .word, scheme: .lexicalClass, maximumCount: 1).0
        let lastStart = tagged.lastIndex(of: " ").map { tagged.index(after: $0) } ?? tagged.startIndex
        let tags = tagger.tagHypotheses(at: lastStart, unit: .word, scheme: .lexicalClass, maximumCount: 1).0

        func contentEdge(_ token: String, _ tags: [String: Double], at start: String.Index) -> Bool {
            // An actual apostrophe still identifies the contraction.
            guard ambiguousEdges.contains(token) else { return false }
            return tags[NLTag.noun.rawValue] != nil || tags[NLTag.adjective.rawValue] != nil
                || ((token == "id" || token == "im") && tagged[start...].prefix(2) == token.uppercased()
                    && tags[NLTag.otherWord.rawValue] != nil)
        }
        let firstContent = contentEdge(tokens[0], hypotheses, at: tagged.startIndex)
        let lastContent = contentEdge(tokens[tokens.count - 1], tags, at: lastStart)
        guard !TitleCandidates.functionEdge.contains(first) || firstContent,
              !(TitleCandidates.functionEdge.contains(last) || TitleCandidates.badEnd.contains(last)) || lastContent,
              firstContent || lastContent || !words.allSatisfy({ TitleCandidates.stopwords.contains($0) }) else { return false }

        // A changed verb lemma and a following function word distinguish past-tense
        // clause fragments from nouns such as "Need for Speed".
        if words.count > 1, first.hasSuffix("ed"), TitleCandidates.functionEdge.contains(words[1]),
           hypotheses[NLTag.verb.rawValue, default: 0] > 0.5,
           let lemma = tagger.tag(at: tagged.startIndex, unit: .word, scheme: .lemma).0, lemma.rawValue != first { return false }
        let edgeTags: [NLTag] = [.interjection, .pronoun, .preposition, .conjunction, .determiner]
        if edgeTags.contains(where: { hypotheses[$0.rawValue, default: 0] > 0.8 }) { return false }
        // An imperative with an embedded clause can end in a verb ("Scan what you ship").
        let embeddedClause = words.count == 4 && words[1] == "what"
            && ["you", "we", "they", "it", "i", "he", "she"].contains(words[2])
        let relativeClause = words.count >= 3 && words[words.count - 2] == "who"
        // A standalone inflected verb has no surrounding words to disambiguate its class.
        let inflectedVerb = words.count == 1 && tagger.tag(at: lastStart, unit: .word, scheme: .lemma).0.map { $0.rawValue != last } == true
        if tags[NLTag.verb.rawValue, default: 0] > (relativeClause || inflectedVerb ? 0.5 : 0.8), !embeddedClause { return false }
        if edgeTags.contains(where: { tags[$0.rawValue, default: 0] > 0.8 }) { return false }
        return true
    }

    private typealias TimedWord = (key: String, time: Double, end: Double)

    /// Find the first occurrence, ignoring filled pauses and repeated intermediate words.
    /// A gap over 1.2 seconds starts a new phrase in the edited transcript.
    private static func time(of wanted: [String], in words: [TimedWord]) -> Double? {
        guard let first = wanted.first else { return nil }
        for start in words.indices where words[start].key == first {
            var matched = 1
            var previous = first
            var previousEnd = words[start].end
            for word in words.dropFirst(start + 1) {
                if matched == wanted.count { break }
                if word.time - previousEnd > 1.2 { break }
                previousEnd = max(previousEnd, word.end)
                if word.key == wanted[matched] { matched += 1; previous = word.key }
                else if !fillers.contains(word.key), word.key != previous { break }
            }
            if matched == wanted.count { return words[start].time }
        }
        return nil
    }

    /// Ask twice at most, then use the existing ranker to fill any remaining slots.
    /// Cancellation is propagated even when the model returns a late response.
    @concurrent
    public static func options(in transcript: ChapterTranscript, from start: Double, to end: Double,
                               context: String = "", excluding existingTitles: [String] = [],
                               generate: Generate = onDevice) async throws -> [ChapterTitleOption] {
        try await candidates(in: transcript, from: start, to: end, context: context,
                             excluding: existingTitles, limit: 5, keepExcluded: false, generate: generate)
    }

    @concurrent
    fileprivate static func candidates(in transcript: ChapterTranscript, from start: Double, to end: Double,
                                       context: String, excluding existingTitles: [String], limit: Int,
                                       keepExcluded: Bool, generate: Generate) async throws -> [ChapterTitleOption] {
        try Task.checkCancellation()
        let (words, segments) = ChapterTitleOptions.words(in: transcript, from: start, to: end)
        guard !words.isEmpty else { return [] }
        let text = words.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: " ")
        let spokenWords: [TimedWord] = words.flatMap { word in keys(word.text).map { ($0, word.start, word.end) } }
        var correctedWords: [String: [String]] = [:]
        let correctedTranscript: [TimedWord] = words.flatMap { word in
            let corrected = correctedWords[word.text] ?? keys(ChapterTitleOptions.correctSpelling(
                word.text.trimmingCharacters(in: .whitespacesAndNewlines), using: context))
            correctedWords[word.text] = corrected
            return corrected.map { ($0, word.start, word.end) }
        }
        let vocabulary = Set(keys(text + " " + context))
        let excluded = Set(existingTitles.map(identity))
        var seen: Set<String> = []
        var found: [ChapterTitleOption] = []
        var eligible: [String] = []

        func accept(_ raw: String, source: ChapterTitleOption.Source) -> Bool {
            let cleaned = clean(raw)
            guard !hasFillerOrInterjection(cleaned) else { return false }
            let corrected = TitleCase.apply(ChapterTitleOptions.correctSpelling(cleaned, using: context))
            guard shaped(corrected), found.count < limit else { return false }
            let saidAt = time(of: keys(cleaned), in: spokenWords)
                ?? time(of: keys(corrected), in: correctedTranscript)
            let key = identity(corrected)
            let isExcluded = excluded.contains(key)
            guard saidAt != nil || keys(corrected).allSatisfy({ vocabulary.contains($0) }),
                  keepExcluded || !isExcluded, seen.insert(key).inserted else { return false }
            found.append(.init(source: source, text: corrected, detail: saidAt.map { "said at " + ChapterTitleOptionsBuilder.clock($0) }))
            if !isExcluded { eligible.append(corrected) }
            return !isExcluded
        }

        let prompt = "What the hosts said in this chapter: \(excerpt(text))\nWrite 6 different titles for this chapter, one per line, nothing else. At least 4 must be phrases quoted from the text above."
        var next = prompt
        do {
            for _ in 0..<2 {
                let request = next
                let response = try await ChapterTitleModelGate.shared.withSession { try await generate(request) }
                try Task.checkCancellation()
                var rejected: [String] = []
                for line in response.split(whereSeparator: { $0.isNewline }) {
                    if found.count == limit { break }
                    if !accept(String(line), source: .generated) { rejected.append(String(line)) }
                }
                if eligible.count >= 3 { break }
                next = prompt + "\nRejected titles: \(rejected.joined(separator: "; ")). Already accepted: \(eligible.joined(separator: "; ")). Try different titles of 1 to 4 words."
            }
        } catch {
            try Task.checkCancellation()
        }
        try Task.checkCancellation()
        if found.count < limit {
            for suggestion in ChapterTitleOptions.spoken(words, phraseOf: segments, limit: 20) {
                if found.count == limit { break }
                _ = accept(suggestion.text, source: .spoken)
            }
        }
        try Task.checkCancellation()
        return found
    }
}

/// Observable candidate pools and in-flight work keyed by the current chapter range.
/// Other chapter titles inform retries, while display-time filtering handles renames.
@MainActor
@Observable
public final class ChapterTitleWork {
    private var results: [UUID: [ChapterTitleOption]] = [:]
    private var keys: [UUID: String] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]

    public init() {}

    public var hasWork: Bool { !keys.isEmpty }

    public func hasWork(for id: UUID, key: String) -> Bool { keys[id] == key }

    public func options(for id: UUID, key: String) -> [ChapterTitleOption] {
        keys[id] == key ? results[id] ?? [] : []
    }

    public func isPending(_ id: UUID, key: String) -> Bool {
        keys[id] == key && results[id] == nil
    }

    public func retain(_ current: [UUID: String]) {
        for id in Array(keys.keys) where current[id] != keys[id] {
            tasks.removeValue(forKey: id)?.cancel()
            keys[id] = nil
            results[id] = nil
        }
    }

    public func compute(_ id: UUID, key: String, transcript: ChapterTranscript, start: Double, end: Double,
                        context: String, excluding titles: [String], generate: @escaping ChapterTitleGenerator.Generate) {
        guard keys[id] != key else { return }
        tasks[id]?.cancel()
        keys[id] = key
        results[id] = nil
        tasks[id] = Task { [weak self] in
            let found = try? await ChapterTitleGenerator.candidates(in: transcript, from: start, to: end,
                                                                    context: context, excluding: titles, limit: .max,
                                                                    keepExcluded: true, generate: generate)
            guard let self, !Task.isCancelled else { return }
            self.results[id] = found ?? []
            self.tasks[id] = nil
        }
    }

    public func wait() async {
        for task in Array(tasks.values) { await task.value }
    }
}
