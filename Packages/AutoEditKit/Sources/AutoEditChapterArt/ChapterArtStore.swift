import CoreGraphics
import CryptoKit
import Foundation

/// On-disk cache of one chapter's candidates, keyed by its links, so reopening a chapter (or
/// the episode) shows them without the network. Each key is a folder holding `manifest.json`
/// and the candidates' `NN-square.jpg` / `NN-original.<ext>` files.
public struct ChapterArtCache: Sendable {
    public struct Manifest: Codable, Sendable {
        public var format = "autoedit-chapter-art"
        public var formatVersion = 1
        public var primary: URL?
        public var secondary: [URL]
        public var fetched: Date
        public var candidates: [ArtCandidate]
        /// Ranks the user hid ("not this one").
        public var hidden: [Int]
        /// Pages that couldn't be read ("HTTP 403 for example.com").
        public var errors: [String]
        /// The primary page's description (for generation prompts).
        public var pageDescription: String?

        public init(primary: URL?, secondary: [URL], fetched: Date = Date(), candidates: [ArtCandidate], hidden: [Int] = [], errors: [String] = []) {
            self.primary = primary; self.secondary = secondary; self.fetched = fetched
            self.candidates = candidates; self.hidden = hidden; self.errors = errors
        }
    }

    public var directory: URL
    public init(directory: URL) { self.directory = directory }

    /// The cache key for a chapter's links (the primary first; secondaries in order).
    public static func key(primary: URL?, secondary: [URL]) -> String {
        let text = ([primary?.absoluteString ?? "-"] + secondary.map(\.absoluteString)).joined(separator: "\n")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined().prefix(20).description
    }

    public func folder(forKey key: String) -> URL { directory.appendingPathComponent(key, isDirectory: true) }

    static func prefix(_ rank: Int) -> String { String(format: "%02d", rank) }

    /// The square JPEG of a cached candidate.
    public func squareURL(key: String, rank: Int) -> URL { folder(forKey: key).appendingPathComponent("\(Self.prefix(rank))-square.jpg") }

    /// The cached manifest with each candidate's image data loaded (candidates whose files are gone are dropped).
    public func load(key: String) -> Manifest? {
        let dir = folder(forKey: key)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              var m = try? dec.decode(Manifest.self, from: data) else { return nil }
        m.candidates = m.candidates.compactMap { c in
            var c = c
            guard let sq = try? Data(contentsOf: squareURL(key: key, rank: c.rank)) else { return nil }
            c.square = sq
            c.original = (try? Data(contentsOf: dir.appendingPathComponent("\(Self.prefix(c.rank))-original.\(c.originalExtension)"))) ?? Data()
            return c
        }
        return m
    }

    /// Write the manifest and any candidate files not yet on disk.
    public func store(_ m: Manifest, key: String) throws {
        let dir = folder(forKey: key)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for c in m.candidates where !c.square.isEmpty && !FileManager.default.fileExists(atPath: squareURL(key: key, rank: c.rank).path) {
            try c.write(to: dir, prefix: Self.prefix(c.rank))
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(m).write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
    }

    /// Forget a key (Find Again).
    public func remove(key: String) { try? FileManager.default.removeItem(at: folder(forKey: key)) }
}

/// One chapter art decision, appended to a JSON Lines file per month, so the ranking can learn
/// from what the user picks, hides and generates. Never holds API keys or image data.
public struct ChapterArtLabel: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable {
        /// A candidate became the chapter's picture.
        case pick
        /// "Not this one".
        case hide
        case unhide
        /// Generated art was made (`picked` = the new candidate) or failed (`error`).
        case generate
        /// The user chose their own file / dropped an image instead.
        case file
        /// The generation prompt was copied to paste into the Gemini app or ChatGPT (no image yet).
        case copyPrompt
    }

    public struct Offered: Codable, Sendable, Equatable {
        public var rank: Int
        public var origin: String
        public var pageURL: String?
        public var imageURL: String?
        public var source: String?
        public var width: Int
        public var height: Int
        public var generator: String?

        public init(_ c: ArtCandidate) {
            rank = c.rank; origin = c.origin.rawValue; pageURL = c.pageURL?.absoluteString; imageURL = c.imageURL?.absoluteString
            source = c.source?.rawValue; width = c.width; height = c.height; generator = c.generator
        }
    }

    public var format = "autoedit-chapter-art-label"
    public var formatVersion = 1
    public var date: Date
    public var app: String
    /// "editor" (the multitrack editor) or "metadata" (the main window).
    public var window: String
    public var action: Action
    public var chapterTitle: String
    public var chapterURL: String?
    public var topicHeading: String?
    public var episode: String?
    public var offered: [Offered]
    public var picked: Offered?
    public var error: String?
    /// A hand-adjusted crop of the picked candidate's original: x, y, width, height in source pixels.
    public var crop: [Int]?

    public init(date: Date = Date(), app: String, window: String, action: Action, chapterTitle: String, chapterURL: String?,
                topicHeading: String?, episode: String?, offered: [ArtCandidate], picked: ArtCandidate?, error: String? = nil, crop: CGRect? = nil) {
        self.date = date; self.app = app; self.window = window; self.action = action; self.chapterTitle = chapterTitle
        self.chapterURL = chapterURL; self.topicHeading = topicHeading; self.episode = episode
        self.offered = offered.map(Offered.init); self.picked = picked.map(Offered.init); self.error = error
        self.crop = crop.map { [Int($0.minX), Int($0.minY), Int($0.width), Int($0.height)] }
    }

    /// Append to `<directory>/chapter-art-labels-YYYY-MM.jsonl`.
    public func append(in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyy-MM"
        let url = directory.appendingPathComponent("chapter-art-labels-\(f.string(from: date)).jsonl")
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        var line = try enc.encode(self)
        line.append(0x0A)
        // Create exclusively so two writers can't both "create" and overwrite each other; otherwise append.
        if !FileManager.default.fileExists(atPath: url.path) {
            do { try line.write(to: url, options: .withoutOverwriting); return } catch { /* created meanwhile: append below */ }
        }
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.seekToEnd()
        try h.write(contentsOf: line)
    }

    public static func read(_ url: URL) throws -> [ChapterArtLabel] {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        // A truncated or corrupt line (e.g. a crash mid-append) is skipped; it must not hide the rest.
        return try String(decoding: Data(contentsOf: url), as: UTF8.self).split(separator: "\n").compactMap {
            try? dec.decode(ChapterArtLabel.self, from: Data($0.utf8))
        }
    }
    }
}
