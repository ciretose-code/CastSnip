import CryptoKit
import Foundation

/// A timed transcript of one finished (mixed) episode, from on-device speech recognition.
///
/// `phrases` are the recognizer's result segments (roughly sentences, punctuated);
/// each holds its words with times in seconds from the start of the file.
public struct ChapterTranscript: Codable, Sendable, Equatable {
    public struct Word: Codable, Sendable, Equatable {
        public var text: String
        public var start: Double
        public var end: Double
        public init(text: String, start: Double, end: Double) { self.text = text; self.start = start; self.end = end }
    }
    public struct Phrase: Codable, Sendable, Equatable {
        public var words: [Word]
        public init(words: [Word]) { self.words = words }
        public var start: Double { words.first?.start ?? 0 }
        public var end: Double { words.last?.end ?? 0 }
        public var text: String { ChapterText.join(words.map(\.text)) }
    }
    public var format = "autoedit-chapter-transcript"
    public var formatVersion = 1
    /// SHA-256 of the audio file bytes (the key labels and caches use).
    public var audioSHA256: String
    public var duration: Double
    public var recognizer: String
    public var locale: String
    public var phrases: [Phrase]

    public init(audioSHA256: String, duration: Double, recognizer: String, locale: String, phrases: [Phrase]) {
        self.audioSHA256 = audioSHA256; self.duration = duration; self.recognizer = recognizer
        self.locale = locale; self.phrases = phrases
    }

    public var words: [Word] { phrases.flatMap(\.words) }

    public static func read(_ url: URL) throws -> ChapterTranscript {
        try JSONDecoder().decode(ChapterTranscript.self, from: Data(contentsOf: url))
    }

    public func write(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        try enc.encode(self).write(to: url, options: .atomic)
    }
}

public enum ChapterText {
    /// Join recognizer runs: they carry their own leading spaces; trim the result.
    public static func join(_ parts: [String]) -> String {
        let s = parts.joined()
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "  ", with: " ")
    }

    /// Lowercased word tokens (letters, apostrophes, digits), like the benchmark prototype's tokenizer.
    public static func tokens(_ text: String) -> [String] {
        var out: [String] = []
        var cur = ""
        for ch in text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'") {
            if ch.isLetter || ch.isNumber || (ch == "'" && !cur.isEmpty) {
                cur.append(ch)
            } else if !cur.isEmpty {
                out.append(cur.hasSuffix("'") ? String(cur.dropLast()) : cur); cur = ""
            }
        }
        if !cur.isEmpty { out.append(cur.hasSuffix("'") ? String(cur.dropLast()) : cur) }
        return out
    }
}

public enum AudioDigest {
    /// SHA-256 of the file bytes, lowercase hex (same as AutoEditKit's source hash).
    public static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
