import AVFoundation
import Foundation
#if canImport(Speech)
import Speech
#endif

public enum ChapterError: Error, LocalizedError, Equatable {
    case speechUnavailable(String)
    case badModel(String)
    case emptyTranscript

    public var errorDescription: String? {
        switch self {
        case .speechUnavailable(let s): return "On-device speech recognition is unavailable: \(s)"
        case .badModel(let s): return "Chapter model problem: \(s)"
        case .emptyTranscript: return "No speech was recognized in this audio."
        }
    }
}

#if canImport(Speech)
/// On-device transcription with Apple's SpeechAnalyzer/SpeechTranscriber (macOS 26+, iOS 26+).
/// Nothing leaves the Mac. The English model is a system asset; if it is not yet
/// installed the system downloads it once (the only time this touches the network,
/// and it never uploads audio).
@available(macOS 26.0, iOS 26.0, *)
public enum ChapterTranscriber {
    public static let recognizerID = "apple-speechtranscriber-v1"

    /// Whether the speech model for `locale` is installed (no download needed).
    public static func isInstalled(locale: Locale = Locale(identifier: "en-US")) async -> Bool {
        let installed = await SpeechTranscriber.installedLocales
        return installed.contains { $0.identifier(.bcp47) == locale.identifier(.bcp47) }
    }

    /// Transcribe `url`. `progress` gets 0...1 (audio position of the latest result).
    public static func transcribe(_ url: URL, sha256: String? = nil, locale: Locale = Locale(identifier: "en-US"),
                                  progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> ChapterTranscript {
        guard let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw ChapterError.speechUnavailable("language \(locale.identifier) not supported")
        }
        let transcriber = SpeechTranscriber(locale: supported, transcriptionOptions: [], reportingOptions: [],
                                            attributeOptions: [.audioTimeRange])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        let file = try AVAudioFile(forReading: url)
        let duration = Double(file.length) / file.fileFormat.sampleRate
        let digest = try sha256 ?? AudioDigest.sha256(url)
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        let collector = Task { () -> [ChapterTranscript.Phrase] in
            var phrases: [ChapterTranscript.Phrase] = []
            for try await result in transcriber.results {
                var words: [ChapterTranscript.Word] = []
                for run in result.text.runs {
                    let text = String(result.text[run.range].characters)
                    guard let range = run.audioTimeRange else {
                        // punctuation without timing: attach to the previous word
                        if !words.isEmpty { words[words.count - 1].text += text }
                        continue
                    }
                    if text.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                    words.append(.init(text: text, start: range.start.seconds, end: range.end.seconds))
                }
                if !words.isEmpty {
                    phrases.append(.init(words: words))
                    if duration > 0 { progress(min(1, words.last!.end / duration)) }
                }
                try Task.checkCancellation()
            }
            return phrases
        }
        do {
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
        let phrases = try await collector.value.sorted { $0.start < $1.start }
        guard !phrases.isEmpty else { throw ChapterError.emptyTranscript }
        progress(1)
        return ChapterTranscript(audioSHA256: digest, duration: duration, recognizer: recognizerID,
                                 locale: supported.identifier(.bcp47), phrases: phrases)
    }
}
#endif
