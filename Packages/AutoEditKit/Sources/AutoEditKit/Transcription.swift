import AVFoundation
import Foundation
import os
#if canImport(Speech)
import Speech
#endif

/// One recognized word on one track, in source seconds.
public struct TranscriptWord: Codable, Sendable, Equatable {
    public var text: String
    public var start: Double
    public var end: Double
    public var confidence: Double?
    public init(text: String, start: Double, end: Double, confidence: Double? = nil) {
        self.text = text; self.start = start; self.end = end; self.confidence = confidence
    }
}

/// Word-level transcripts of the two host tracks.
public struct Transcript: Codable, Sendable, Equatable {
    public var engine: String
    public var locale: String
    public var tracks: [[TranscriptWord]]
    public init(engine: String, locale: String, tracks: [[TranscriptWord]]) {
        self.engine = engine; self.locale = locale; self.tracks = tracks
    }

    /// Word times on the shared timeline. File time plus each track's start delay.
    /// Unchanged when both tracks still start at frame 0.
    public func aligned(to plan: EditPlan) -> Transcript {
        guard plan.hasTrackShift else { return self }
        var copy = self
        for t in copy.tracks.indices where t < 2 {
            let delay = Double(plan.shiftFrames(t)) / plan.sampleRate
            guard delay != 0 else { continue }
            copy.tracks[t] = copy.tracks[t].map { w in
                TranscriptWord(text: w.text, start: w.start + delay, end: w.end + delay, confidence: w.confidence)
            }
        }
        return copy
    }
}

public enum TranscriptionError: Error, CustomStringConvertible {
    case unavailable, unsupportedLocale(String), assetsMissing(String)
    public var description: String {
        switch self {
        case .unavailable: "On-device speech transcription is not available on this Mac."
        case .unsupportedLocale(let l): "On-device transcription does not support \(l)."
        case .assetsMissing(let l): "The on-device speech model for \(l) is not installed (System Settings can download it)."
        }
    }
}

#if canImport(Speech)
/// On-device transcription with Apple's SpeechAnalyzer (macOS 26+): no network, no
/// Python. Word timings come from the `audioTimeRange` attribute of each run.
@available(macOS 26.0, iOS 26.0, *)
public enum SpeechTranscription {
    public static let engine = "apple-speechtranscriber"

    static func transcriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                          attributeOptions: [.audioTimeRange, .transcriptionConfidence])
    }

    /// The supported locale closest to `locale`, after making sure its model is installed.
    /// `allowDownload`: ask the system to install a missing model (a system download, not
    /// the app's own network access). Off by default.
    public static func prepare(locale: Locale = Locale(identifier: "en-US"), allowDownload: Bool = false) async throws -> Locale {
        guard SpeechTranscriber.isAvailable else { throw TranscriptionError.unavailable }
        guard let l = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw TranscriptionError.unsupportedLocale(locale.identifier)
        }
        let module = transcriber(l)
        switch await AssetInventory.status(forModules: [module]) {
        case .installed, .supported:
            // `.supported` with an installed locale runs (seen on macOS 27); a truly
            // missing model fails at analysis with a clear error.
            if await SpeechTranscriber.installedLocales.contains(where: { $0.identifier(.bcp47) == l.identifier(.bcp47) }) { return l }
            fallthrough
        default:
            guard allowDownload, let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else {
                throw TranscriptionError.assetsMissing(l.identifier)
            }
            try await request.downloadAndInstall()
            return l
        }
    }

    /// Words of one audio file, in file seconds. Stops with `CancellationError` when the
    /// calling task is cancelled; `progress` gets 0...1 (audio position of the latest result).
    public static func words(of url: URL, locale: Locale,
                             progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> [TranscriptWord] {
        let module = transcriber(locale)
        let file = try AVAudioFile(forReading: url)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        let analyzer = try await SpeechAnalyzer(inputAudioFile: file, modules: [module], finishAfterFile: true)
        var out: [TranscriptWord] = []
        do {
            for try await result in module.results {
                try Task.checkCancellation()
                if duration > 0 { progress(min(1, result.range.end.seconds / duration)) }
                for run in result.text.runs {
                guard let range = run.audioTimeRange else { continue }
                let text = String(result.text[run.range].characters)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                out.append(TranscriptWord(text: text, start: range.start.seconds, end: range.end.seconds,
                                          confidence: run.transcriptionConfidence))
                }
            }
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
        withExtendedLifetime(analyzer) {}
        progress(1)
        return out.sorted { $0.start < $1.start }
    }

    /// Words of decoded audio (what the editor already holds), in seconds from its start.
    /// The audio is converted to the analyzer's preferred format and streamed in 10 s buffers.
    /// Stops with `CancellationError` when the calling task is cancelled; `progress` gets
    /// 0...1 (the share of audio handed to the analyzer).
    public static func words(of audio: MonoAudio, locale: Locale,
                             progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> [TranscriptWord] {
        let module = transcriber(locale)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]),
              let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: audio.sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: format) else {
            throw AudioError.conversion("speech analyzer format")
        }
        let (stream, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let analyzer = SpeechAnalyzer(modules: [module])
        try await analyzer.prepareToAnalyze(in: format)
        let collect = Task {
            var out: [TranscriptWord] = []
            for try await result in module.results {
                for run in result.text.runs {
                    guard let range = run.audioTimeRange else { continue }
                    let text = String(result.text[run.range].characters)
                    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    out.append(TranscriptWord(text: text, start: range.start.seconds, end: range.end.seconds,
                                              confidence: run.transcriptionConfidence))
                }
            }
            return out
        }
        try await analyzer.start(inputSequence: stream)
        let chunk = Int(audio.sampleRate * 10)
        var offset = 0
        func stop() async {
            input.finish()
            collect.cancel()
            await analyzer.cancelAndFinishNow()
        }
        while offset < audio.samples.count {
            if Task.isCancelled { await stop(); throw CancellationError() }
            progress(Double(offset) / Double(audio.samples.count))
            let n = min(chunk, audio.samples.count - offset)
            guard let inBuf = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(n)) else { break }
            inBuf.frameLength = AVAudioFrameCount(n)
            audio.samples.withUnsafeBufferPointer { inBuf.floatChannelData![0].update(from: $0.baseAddress! + offset, count: n) }
            let capacity = AVAudioFrameCount(Double(n) * format.sampleRate / audio.sampleRate) + 1024
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { break }
            var fed = false
            var error: NSError?
            converter.convert(to: outBuf, error: &error) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return inBuf
            }
            if let error { await stop(); throw error }
            input.yield(AnalyzerInput(buffer: outBuf))
            offset += n
        }
        input.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let words = try await collect.value.sorted { $0.start < $1.start }
        try Task.checkCancellation()
        progress(1)
        return words
    }

    /// Both decoded tracks, transcribed concurrently (the editor's path). Stops with
    /// `CancellationError` when the calling task is cancelled; `progress` gets 0...1 (both tracks).
    public static func transcribe(audio tracks: [MonoAudio], locale: Locale = Locale(identifier: "en-US"),
                                  allowDownload: Bool = false,
                                  progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Transcript {
        let l = try await prepare(locale: locale, allowDownload: allowDownload)
        let overall = CombinedProgress(count: tracks.count, report: progress)
        let words = try await withThrowingTaskGroup(of: (Int, [TranscriptWord]).self) { group in
            for (i, a) in tracks.enumerated() {
                group.addTask { (i, try await words(of: a, locale: l, progress: { overall.update(i, $0) })) }
            }
            var out = [[TranscriptWord]](repeating: [], count: tracks.count)
            for try await (i, w) in group { out[i] = w }
            return out
        }
        return Transcript(engine: engine, locale: l.identifier, tracks: words)
    }

    /// Both tracks from files, transcribed concurrently. Cancellation and `progress` as above.
    public static func transcribe(tracks: [URL], locale: Locale = Locale(identifier: "en-US"),
                                  allowDownload: Bool = false,
                                  progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Transcript {
        let l = try await prepare(locale: locale, allowDownload: allowDownload)
        let overall = CombinedProgress(count: tracks.count, report: progress)
        let words = try await withThrowingTaskGroup(of: (Int, [TranscriptWord]).self) { group in
            for (i, url) in tracks.enumerated() {
                group.addTask { (i, try await words(of: url, locale: l, progress: { overall.update(i, $0) })) }
            }
            var out = [[TranscriptWord]](repeating: [], count: tracks.count)
            for try await (i, w) in group { out[i] = w }
            return out
        }
        return Transcript(engine: engine, locale: l.identifier, tracks: words)
    }
}
#endif

/// The mean of several parts' progress (each 0...1), reported as it changes. Thread-safe:
/// `report` runs under the lock, one call at a time and never with a smaller value.
/// It must not call `update`.
final class CombinedProgress: Sendable {
    private let parts: OSAllocatedUnfairLock<[Double]>
    private let report: @Sendable (Double) -> Void
    init(count: Int, report: @escaping @Sendable (Double) -> Void) {
        parts = OSAllocatedUnfairLock(initialState: [Double](repeating: 0, count: max(1, count)))
        self.report = report
    }
    func update(_ part: Int, _ value: Double) {
        parts.withLock { p in
            p[part] = max(p[part], min(1, max(0, value)))
            report(p.reduce(0, +) / Double(p.count))
        }
    }
}
