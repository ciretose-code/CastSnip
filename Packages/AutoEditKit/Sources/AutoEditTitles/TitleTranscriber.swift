import AVFoundation
import Foundation
#if canImport(Speech)
import Speech

/// On-device transcription of a finished episode with Apple's SpeechAnalyzer.
///
/// Runs offline once the system's speech assets for the locale are installed
/// (they usually are for the user's language; `prepare()` installs them if not,
/// which is the one step that may download from Apple). About 60x real time on
/// Apple silicon: a 30-minute episode takes ~30 s.
@available(macOS 26.0, iOS 26.0, *)
public enum TitleTranscriber {
    public enum Failure: Error, LocalizedError {
        case unsupportedLocale(String)
        public var errorDescription: String? {
            switch self {
            case .unsupportedLocale(let id): return "On-device transcription does not support \(id)."
            }
        }
    }

    /// Ensures the speech model for `locale` is installed.
    public static func prepare(locale: Locale = Locale(identifier: "en-US")) async throws -> (SpeechTranscriber, Locale) {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw Failure.unsupportedLocale(locale.identifier)
        }
        let transcriber = SpeechTranscriber(locale: supported, transcriptionOptions: [], reportingOptions: [],
                                            attributeOptions: [.audioTimeRange])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        return (transcriber, supported)
    }

    /// Transcribes an audio file. `progress` receives the fraction of audio done (0...1).
    /// Stops with `CancellationError` when the calling task is cancelled.
    public static func transcribe(_ url: URL, locale: Locale = Locale(identifier: "en-US"),
                                  progress: (@Sendable (Double) -> Void)? = nil) async throws -> TitleTranscript {
        let (transcriber, resolved) = try await prepare(locale: locale)
        let file = try AVAudioFile(forReading: url)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task { () -> [TitleTranscript.Word] in
            var words: [TitleTranscript.Word] = []
            var segment = 0
            for try await result in transcriber.results {
                let segmentWords = Self.words(in: result.text, segment: segment)
                guard !segmentWords.isEmpty else { continue }
                words += segmentWords
                segment += 1
                if let end = segmentWords.last?.end, duration > 0 { progress?(min(1, end / duration)) }
            }
            return words
        }
        do {
            // the collector is a separate task: stop it and the analyzer when the caller is cancelled
            try await withTaskCancellationHandler {
                if let last = try await analyzer.analyzeSequence(from: file) {
                    try await analyzer.finalizeAndFinish(through: last)
                } else {
                    await analyzer.cancelAndFinishNow()
                }
            } onCancel: {
                collector.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            collector.cancel()
            throw error
        }
        try Task.checkCancellation()
        let words = try await collector.value
        progress?(1)
        return TitleTranscript(engine: "SpeechTranscriber \(resolved.identifier(.bcp47))",
                               duration: duration, words: words)
    }

    /// Transcribes only `start...end` seconds of an audio file, on its own (the clip is
    /// decoded with `AVAudioFile`, the same decoder full transcription uses, and written
    /// to a temporary file). Word times are returned in the original file's seconds.
    /// Used offline to check that a suggestion's stated range really contains its words.
    public static func transcribe(_ url: URL, from start: Double, to end: Double,
                                  locale: Locale = Locale(identifier: "en-US")) async throws -> TitleTranscript {
        let source = try AVAudioFile(forReading: url)
        let rate = source.processingFormat.sampleRate
        let first = AVAudioFramePosition(max(0, start) * rate)
        let last = min(source.length, AVAudioFramePosition(max(start, end) * rate))
        let count = AVAudioFrameCount(max(0, last - first))
        let clip = FileManager.default.temporaryDirectory.appendingPathComponent("autotitle-clip-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: clip) }
        do {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: max(1, count)) else {
                throw CocoaError(.fileReadUnknown)
            }
            source.framePosition = first
            if count > 0 { try source.read(into: buffer, frameCount: count) }
            let out = try AVAudioFile(forWriting: clip, settings: source.processingFormat.settings,
                                      commonFormat: source.processingFormat.commonFormat,
                                      interleaved: source.processingFormat.isInterleaved)
            try out.write(from: buffer)
        }
        var t = try await transcribe(clip, locale: locale)
        let offset = Double(first) / rate
        for i in t.words.indices { t.words[i].start += offset; t.words[i].end += offset }
        t.duration = Double(count) / rate
        return t
    }

    /// Splits a result's attributed text into whitespace-separated words, each timed by
    /// the audio time ranges of the runs it overlaps (see `timeWords`).
    static func words(in text: AttributedString, segment: Int) -> [TitleTranscript.Word] {
        var pieces: [WordPiece] = []
        var current = WordPiece()
        func flush() {
            if !current.text.isEmpty { pieces.append(current) }
            current = WordPiece()
        }
        for (runIndex, run) in text.runs.enumerated() {
            let piece = String(text[run.range].characters)
            let range = run.audioTimeRange.map { RunTime(index: runIndex, start: $0.start.seconds, end: $0.end.seconds) }
            for ch in piece {
                if ch.isWhitespace {
                    flush()
                } else {
                    current.text.append(ch)
                    if let range { current.add(range) }
                }
            }
        }
        flush()
        return timeWords(pieces, segment: segment)
    }

    struct RunTime: Equatable {
        var index: Int
        var start: Double
        var end: Double
    }

    /// One whitespace-separated word and the timed runs it touches, with how many of
    /// its characters fall in each.
    struct WordPiece: Equatable {
        var text = ""
        var runs: [(run: RunTime, chars: Int)] = []
        mutating func add(_ run: RunTime) {
            if let last = runs.indices.last, runs[last].run.index == run.index { runs[last].chars += 1 }
            else { runs.append((run, 1)) }
        }
        static func == (a: WordPiece, b: WordPiece) -> Bool {
            a.text == b.text && a.runs.map(\.run) == b.runs.map(\.run) && a.runs.map(\.chars) == b.runs.map(\.chars)
        }
    }

    /// Word times from run times:
    /// - a run that covers several words is split across them by character count
    ///   (v1 gave every word the whole run, so a phrase inside it got the run's start);
    /// - a word with no timed run is interpolated between its timed neighbours, by
    ///   character count (v1 gave it the previous word's end and zero length).
    static func timeWords(_ pieces: [WordPiece], segment: Int) -> [TitleTranscript.Word] {
        // characters of each run across all words, and how many come before each word
        var runChars: [Int: Int] = [:]
        for p in pieces { for r in p.runs { runChars[r.run.index, default: 0] += r.chars } }
        var seen: [Int: Int] = [:]
        var times: [(Double, Double)?] = []
        for p in pieces {
            var lo = Double.infinity, hi = -Double.infinity
            for r in p.runs {
                let total = Double(max(1, runChars[r.run.index] ?? 1))
                let before = Double(seen[r.run.index] ?? 0)
                let dur = max(0, r.run.end - r.run.start)
                lo = min(lo, r.run.start + dur * before / total)
                hi = max(hi, r.run.start + dur * (before + Double(r.chars)) / total)
                seen[r.run.index, default: 0] += r.chars
            }
            times.append(p.runs.isEmpty ? nil : (lo, hi))
        }
        // untimed stretches: share the gap between neighbours by characters
        var i = 0
        while i < times.count {
            guard times[i] == nil else { i += 1; continue }
            var j = i
            while j < times.count, times[j] == nil { j += 1 }
            let from = i > 0 ? times[i - 1]!.1 : (j < times.count ? times[j]!.0 : 0)
            let to = j < times.count ? max(from, times[j]!.0) : from
            let chars = pieces[i..<j].map { Double(max(1, $0.text.count)) }
            let total = chars.reduce(0, +)
            var t = from
            for k in i..<j {
                let d = (to - from) * chars[k - i] / total
                times[k] = (t, t + d)
                t += d
            }
            i = j
        }
        return zip(pieces, times).map { p, t in
            TitleTranscript.Word(text: p.text, start: t!.0, end: max(t!.0, t!.1), segment: segment)
        }
    }
}
#endif
