import AutoEditKit
import Foundation

extension ChapterTranscript {
    /// The transcript of the episode as it will be exported, built from the editor's
    /// two-track word transcript (source seconds) and its edit plan, so the chapter
    /// model sees what it was trained on: the finished mix.
    ///
    /// - words inside cuts are dropped; words muted on their track (fillers, removed
    ///   false starts, silence) are dropped; words in a moved clip go where it plays
    /// - times are output (edited-timeline) seconds
    /// - both tracks are merged in time order and split into phrases at pauses over
    ///   `pause` seconds
    public init(edited transcript: Transcript, plan: EditPlan, pause: Double = 1.2) {
        self.init(edited: transcript, plan: plan, pause: pause, checkCancellation: {})
    }

    public init(edited transcript: Transcript, plan: EditPlan, pause: Double = 1.2,
                checkCancellation: () throws -> Void) rethrows {
        try checkCancellation()
        let rate = plan.sampleRate
        let cuts = plan.cuts
        let mutes = plan.silenceMutes + plan.edits.flatMap { e -> [Mute] in
            guard e.isEnabled else { return [] }
            let tracks: [Int]
            switch e.scope { case .track(let t): tracks = [t]; case .muteBoth: tracks = [0, 1]; case .both: tracks = [] }
            return tracks.map { Mute(track: $0, startFrame: e.startFrame, endFrame: e.endFrame, fadeFrames: e.fadeFrames, kind: e.kind.rawValue) }
        }
        var words: [Word] = []
        for (t, track) in transcript.tracks.enumerated() {
            let trackMutes = mutes.filter { $0.track == t }
            let moves = plan.moves.filter { $0.track == t }
            for w in track {
                try checkCancellation()
                let shift = plan.shiftFrames(t)
                let s = Int64((w.start * rate).rounded()) + shift
                let e = max(s, Int64((w.end * rate).rounded()) + shift)
                let mid = (s + e) / 2
                let text = Self.spaced(w.text)
                guard !text.isEmpty else { continue }
                if let m = moves.first(where: { mid >= $0.startFrame && mid < $0.endFrame }) {
                    let dest = plan.destination(m)
                    words.append(Word(text: text, start: Double(dest + (s - m.startFrame)) / rate,
                                      end: Double(dest + (e - m.startFrame)) / rate))
                    continue
                }
                if cuts.contains(where: { mid >= $0.startFrame && mid < $0.endFrame }) { continue }
                if trackMutes.contains(where: { mid >= $0.startFrame && mid < $0.endFrame }) { continue }
                let os = plan.outputFrame(ofSource: s)
                let oe = max(os, plan.outputFrame(ofSource: e))
                words.append(Word(text: text, start: Double(os) / rate, end: Double(oe) / rate))
            }
        }
        try checkCancellation()
        words.sort { ($0.start, $0.end) < ($1.start, $1.end) }
        try checkCancellation()
        var phrases: [Phrase] = []
        var group: [Word] = []
        var groupEnd = -Double.infinity
        for w in words {
            try checkCancellation()
            if !group.isEmpty && w.start - groupEnd > pause {
                phrases.append(Phrase(words: group)); group = []
            }
            group.append(w)
            groupEnd = group.count == 1 ? w.end : max(groupEnd, w.end)
        }
        if !group.isEmpty { phrases.append(Phrase(words: group)) }
        let key = plan.sources.map { $0.sha256.isEmpty ? $0.path : String($0.sha256.prefix(16)) }.joined(separator: "-")
        self.init(audioSHA256: "edited-" + key, duration: Double(plan.outputFrames) / rate,
                  recognizer: transcript.engine, locale: transcript.locale, phrases: phrases)
    }

    /// A recognizer run with a leading space before words (runs from two tracks are
    /// interleaved, so a run's own spacing can't be trusted); punctuation stays attached.
    static func spaced(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let c = t.first else { return "" }
        return c.isLetter || c.isNumber ? " " + t : t
    }
}

extension ChapterSuggester {
    /// Suggest chapter starts for the edit being made: marks anchored in the plan
    /// (pending, with the keyword label as a hint), in time order.
    public func suggestMarks(transcript: Transcript, plan: EditPlan) throws -> [ChapterMark] {
        let edited = ChapterTranscript(edited: transcript, plan: plan)
        guard !edited.phrases.isEmpty else { return [] }
        return try suggest(edited).map { s in
            let base = ChapterMark(anchorFrame: 0, keywords: s.title == "Chapter" ? "" : s.title, status: .pending,
                                   score: s.score, modelID: model.modelID)
            var m = plan.placing(base, atOutput: Int64((s.time * plan.sampleRate).rounded()))
            m.markProposed()
            return m
        }
    }
}
