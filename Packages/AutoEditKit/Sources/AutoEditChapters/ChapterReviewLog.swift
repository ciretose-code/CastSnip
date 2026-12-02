import Foundation

/// The user's accept/reject decisions on chapter suggestions, as training labels.
///
/// One file per episode audio, keyed by its SHA-256 (same pattern as AutoEditKit's
/// `ReviewLog`), in Application Support/AutoEdit/Chapters. Rewritten on every change.
///
/// Label meaning per record (`status`):
/// - `accepted`: a real chapter start. `finalTime` is where the user left it (a nudge or
///   drag is a timing correction; `proposedTime` is what the model said).
/// - `rejected`: not a chapter start.
/// - `pending`: not reviewed (no label).
/// `chapters` snapshots the document's real chapter starts when the log was written, so
/// starts the user added by hand show up as misses.
public struct ChapterReviewLog: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable { case pending, accepted, rejected }

    public struct Record: Codable, Sendable, Equatable, Identifiable {
        public var id: UUID
        public var proposedTime: Double
        public var proposedTitle: String
        public var score: Float
        public var status: Status
        /// Current time (moved by nudges/drags); for accepted records, the chapter start.
        public var finalTime: Double
        public var finalTitle: String?
        public var auditioned: Bool
        public var decided: Date?

        public init(suggestion s: ChapterSuggestion) {
            id = s.id; proposedTime = s.time; proposedTitle = s.title; score = s.score
            status = .pending; finalTime = s.time; finalTitle = nil; auditioned = false; decided = nil
        }

        public var moved: Bool { abs(finalTime - proposedTime) >= 0.05 }
    }

    public struct Mark: Codable, Sendable, Equatable {
        public var time: Double
        public var title: String
        public init(time: Double, title: String) { self.time = time; self.title = title }
    }

    public var format = "autoedit-chapter-review"
    public var formatVersion = 1
    public var app: String
    public var updated: Date
    public var audioSHA256: String
    public var audioName: String?
    public var duration: Double
    public var modelID: String
    public var recognizer: String
    public var records: [Record]
    public var chapters: [Mark]

    public init(app: String, audioSHA256: String, audioName: String?, duration: Double, modelID: String, recognizer: String,
                suggestions: [ChapterSuggestion], now: Date = Date()) {
        self.app = app; updated = now; self.audioSHA256 = audioSHA256; self.audioName = audioName
        self.duration = duration; self.modelID = modelID; self.recognizer = recognizer
        records = suggestions.map(Record.init(suggestion:)); chapters = []
    }

    /// Stable file name for an audio file's labels.
    public static func fileName(audioSHA256: String) -> String { "chapters-\(audioSHA256.prefix(16)).json" }

    public static func read(_ url: URL) throws -> ChapterReviewLog {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try dec.decode(ChapterReviewLog.self, from: Data(contentsOf: url))
    }

    public func write(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(self).write(to: url, options: .atomic)
    }

    public var counts: [String: Int] { Dictionary(grouping: records, by: \.status.rawValue).mapValues(\.count) }
}
