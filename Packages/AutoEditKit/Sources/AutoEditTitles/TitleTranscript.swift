import Foundation

/// Word-level transcript of a finished episode, as title suggestion reads it.
///
/// `segment` numbers the transcriber's result chunks (roughly sentences or
/// phrases between pauses); title candidates never cross a segment boundary.
public struct TitleTranscript: Codable, Sendable, Equatable {
    public struct Word: Codable, Sendable, Equatable {
        public var text: String
        public var start: Double
        public var end: Double
        public var segment: Int
        public init(text: String, start: Double, end: Double, segment: Int) {
            self.text = text; self.start = start; self.end = end; self.segment = segment
        }
    }

    public var format = "autotitle-transcript"
    public var formatVersion = 1
    /// What produced it, e.g. "SpeechTranscriber en-US".
    public var engine: String
    public var duration: Double
    public var words: [Word]

    public init(engine: String, duration: Double, words: [Word]) {
        self.engine = engine; self.duration = duration; self.words = words
    }

    /// Builds a transcript from plain segment texts (tests, and transcripts without timing):
    /// words are spread evenly over `duration`.
    public init(segments: [String], duration: Double? = nil, engine: String = "text") {
        let split = segments.map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
        let count = max(1, split.reduce(0) { $0 + $1.count })
        let total = duration ?? Double(count) * 0.4
        var words: [Word] = []
        for (s, ws) in split.enumerated() {
            for w in ws {
                let t = Double(words.count) / Double(count) * total
                words.append(Word(text: w, start: t, end: t + total / Double(count) * 0.9, segment: s))
            }
        }
        self.init(engine: engine, duration: total, words: words)
    }

    public static func read(_ url: URL) throws -> TitleTranscript {
        try JSONDecoder().decode(TitleTranscript.self, from: Data(contentsOf: url))
    }

    public func write(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        try enc.encode(self).write(to: url, options: .atomic)
    }

    /// Words grouped by segment, in order.
    public var segments: [[Word]] {
        var out: [[Word]] = []
        var current = -1
        for w in words {
            if w.segment != current { out.append([]); current = w.segment }
            out[out.count - 1].append(w)
        }
        return out
    }
}

import CryptoKit

/// Transcripts cached in Application Support by audio SHA-256, so an episode is transcribed once.
public enum TitleTranscriptCache {
    /// SHA-256 (hex) of a file's bytes, streamed.
    public static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func directory(app: String) throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = base.appendingPathComponent(app).appendingPathComponent("Transcripts")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static func url(app: String, audioSHA256: String, in directory: URL? = nil) throws -> URL {
        try (directory ?? Self.directory(app: app)).appendingPathComponent("transcript-\(audioSHA256.prefix(16)).json")
    }

    public static func load(app: String, audioSHA256: String, in directory: URL? = nil) -> TitleTranscript? {
        guard let url = try? url(app: app, audioSHA256: audioSHA256, in: directory) else { return nil }
        return try? TitleTranscript.read(url)
    }

    public static func store(_ t: TitleTranscript, app: String, audioSHA256: String, in directory: URL? = nil) throws {
        try t.write(to: url(app: app, audioSHA256: audioSHA256, in: directory))
    }
}
