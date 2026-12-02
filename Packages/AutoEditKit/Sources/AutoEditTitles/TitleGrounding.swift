import Foundation

/// The text check every suggestion must pass before it is shown: its words are exactly a
/// contiguous run of transcript words, and that run starts at the suggestion's `time` and
/// ends at its `end`. Words are compared after `TitleCandidates.normalize`; transcript
/// words that normalize to nothing (stray punctuation) are skipped.
///
/// The audio side of the same promise (that the transcript is right about the range) is
/// checked offline by `title_model/validate.py`.
public enum TitleGrounding {
    /// Times must match to within this many seconds (they are copied, so only rounding).
    public static let tolerance = 0.001

    public static func isGrounded(_ s: TitleSuggester.Suggestion, in transcript: TitleTranscript) -> Bool {
        let keys = s.spoken.split(whereSeparator: \.isWhitespace).map { TitleCandidates.normalize(String($0)) }.filter { !$0.isEmpty }
        let words = transcript.words
        guard !keys.isEmpty, s.end >= s.time else { return false }
        // first word starting at `time` (binary search: words are in time order)
        var lo = 0, hi = words.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if words[mid].start < s.time - tolerance { lo = mid + 1 } else { hi = mid }
        }
        var i = lo
        while i < words.count, abs(words[i].start - s.time) <= tolerance {
            if TitleCandidates.normalize(words[i].text).isEmpty { i += 1; continue }
            var got: [String] = [], j = i, lastEnd = words[i].end
            while j < words.count, got.count < keys.count {
                let k = TitleCandidates.normalize(words[j].text)
                if !k.isEmpty { got.append(k); lastEnd = words[j].end }
                j += 1
            }
            if got == keys && abs(lastEnd - s.end) <= tolerance { return true }
            i += 1
        }
        return false
    }

    /// The suggestions that pass, in order.
    public static func grounded(_ suggestions: [TitleSuggester.Suggestion], in transcript: TitleTranscript) -> [TitleSuggester.Suggestion] {
        suggestions.filter { isGrounded($0, in: transcript) }
    }
}
