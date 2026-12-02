import Foundation

/// A sentence-like stretch of speech: the candidate places a chapter can start.
public struct ChapterUnit: Codable, Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var text: String
    public var tokens: [String]
    public init(start: Double, end: Double, text: String) {
        self.start = start; self.end = end; self.text = text; tokens = ChapterText.tokens(text)
    }
}

public enum ChapterUnits {
    static let clauseStarts: Set<String> = ["so", "well", "okay", "alright", "anyway", "what'd", "what's"]

    /// Split the transcript into sentence-like units: at sentence punctuation, at
    /// pauses over 1.2 s, at 35 words, and before discourse openers ("so", "okay",
    /// "what's ...") once a unit has 4 words.
    public static func make(_ t: ChapterTranscript, maxWords: Int = 35, pause: Double = 1.2) -> [ChapterUnit] {
        let words = t.words.sorted { $0.start < $1.start }
        var units: [ChapterUnit] = []
        var group: [ChapterTranscript.Word] = []
        func emit() {
            guard let first = group.first, let last = group.last else { return }
            units.append(ChapterUnit(start: first.start, end: last.end, text: ChapterText.join(group.map(\.text))))
            group = []
        }
        for (i, w) in words.enumerated() {
            let tok = ChapterText.tokens(w.text)
            let next = i + 1 < words.count ? ChapterText.tokens(words[i + 1].text) : []
            let clause = (tok.first.map { clauseStarts.contains($0) } ?? false)
                || (tok == ["how"] && next == ["about"])
                || (tok == ["my"] && ["something", "fun", "topic", "story", "article"].contains(next.first ?? ""))
            if let prev = group.last,
               w.start - prev.end > pause || group.count >= maxWords || (group.count >= 4 && clause) {
                emit()
            }
            group.append(w)
            let trimmed = w.text.trimmingCharacters(in: .whitespaces)
            if let c = trimmed.last, ".!?".contains(c) { emit() }
        }
        emit()
        return units
    }
}
