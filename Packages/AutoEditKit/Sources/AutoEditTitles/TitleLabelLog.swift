import Foundation

/// The user's title choices, as training labels for title suggestion.
///
/// One file per episode audio, keyed by its SHA-256 (the same pattern as
/// `AutoEditKit.ReviewLog`), in Application Support. Each time suggestions are shown
/// a `Session` is appended; when the user picks one or types their own title the
/// session records it. `title_model` can import these files as labels.
///
/// Label meaning (`Session.outcome`):
/// - `picked`: applied suggestion `pickedIndex` and kept it as-is
/// - `picked_edited`: applied a suggestion, then edited it to `finalTitle`
/// - `typed`: ignored the suggestions and typed `finalTitle`
/// - `none`: suggestions shown, title not changed
public struct TitleLabelLog: Codable, Sendable, Equatable {
    public struct Session: Codable, Sendable, Equatable {
        public var id: UUID
        public var shown: Date
        public var source: String
        public var rankerVersion: String
        public var suggestions: [TitleSuggester.Suggestion]
        public var titleBefore: String
        public var pickedIndex: Int?
        public var finalTitle: String?
        public var outcome: String
        public var updated: Date
        /// How many suggestions were visible at first, and whether the user revealed the rest.
        public var initiallyVisible: Int?
        public var expanded: Bool?
        /// Suggestions the user marked "+" (liked or considered), whether or not one was picked.
        public var liked: [Int]?
    }

    public var format = "autotitle-labels"
    public var formatVersion = 1
    public var app: String
    public var audioSHA256: String
    public var audioName: String
    public var sessions: [Session] = []

    public init(app: String, audioSHA256: String, audioName: String) {
        self.app = app; self.audioSHA256 = audioSHA256; self.audioName = audioName
    }

    /// Starts a session for suggestions just shown; returns its id.
    @discardableResult
    public mutating func begin(suggestions: [TitleSuggester.Suggestion], source: String, rankerVersion: String,
                               titleBefore: String, initiallyVisible: Int? = nil, now: Date = Date()) -> UUID {
        let s = Session(id: UUID(), shown: now, source: source, rankerVersion: rankerVersion, suggestions: suggestions,
                        titleBefore: titleBefore, pickedIndex: nil, finalTitle: nil, outcome: "none", updated: now,
                        initiallyVisible: initiallyVisible, expanded: initiallyVisible == nil ? nil : false)
        sessions.append(s)
        return s.id
    }

    /// Records that the hidden suggestions were revealed.
    public mutating func expand(session: UUID, now: Date = Date()) {
        guard let i = sessions.firstIndex(where: { $0.id == session }) else { return }
        sessions[i].expanded = true
        sessions[i].updated = now
    }

    /// Records that suggestion `index` was applied.
    public mutating func pick(_ index: Int, session: UUID, now: Date = Date()) {
        guard let i = sessions.firstIndex(where: { $0.id == session }) else { return }
        sessions[i].pickedIndex = index
        sessions[i].finalTitle = sessions[i].suggestions[safe: index]?.text
        sessions[i].updated = now
        sessions[i].outcome = Self.outcome(sessions[i])
    }

    /// Toggles the "+" mark on suggestion `index` (a title the user liked or considered).
    public mutating func toggleLike(_ index: Int, session: UUID, now: Date = Date()) {
        guard let i = sessions.firstIndex(where: { $0.id == session }), sessions[i].suggestions.indices.contains(index) else { return }
        var liked = Set(sessions[i].liked ?? [])
        if liked.contains(index) { liked.remove(index) } else { liked.insert(index) }
        sessions[i].liked = liked.sorted()
        sessions[i].updated = now
    }

    /// Every suggestion the user marked "+" across sessions (for training labels).
    public var likedTitles: [String] {
        sessions.flatMap { s in (s.liked ?? []).compactMap { s.suggestions[safe: $0]?.text } }
    }

    /// Records the title as it is now (call when the title changes or the episode is saved).
    public mutating func finalize(title: String, session: UUID, now: Date = Date()) {
        guard let i = sessions.firstIndex(where: { $0.id == session }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        sessions[i].finalTitle = trimmed
        sessions[i].updated = now
        sessions[i].outcome = Self.outcome(sessions[i])
    }

    static func outcome(_ s: Session) -> String {
        let final = withoutNumber(s.finalTitle ?? "")
        if let p = s.pickedIndex, let picked = s.suggestions[safe: p] {
            return final == picked.text || final.isEmpty ? "picked" : "picked_edited"
        }
        if final.isEmpty || final == withoutNumber(s.titleBefore) { return "none" }
        return "typed"
    }

    /// "466: Mummy Cheese" -> "Mummy Cheese" (episode-number prefixes are not part of the label).
    public static func withoutNumber(_ title: String) -> String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let m = t.firstMatch(of: /^\d+\s*[:.\-–]\s*/) else { return t }
        return String(t[m.range.upperBound...])
    }

    // MARK: storage

    public static func fileName(audioSHA256: String) -> String { "titles-\(audioSHA256.prefix(16)).json" }

    /// `~/Library/Application Support/<app>/TitleLabels` (inside the container when sandboxed).
    public static func directory(app: String) throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = base.appendingPathComponent(app).appendingPathComponent("TitleLabels")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static func load(app: String, audioSHA256: String, audioName: String, in directory: URL? = nil) -> TitleLabelLog {
        if let dir = directory ?? (try? Self.directory(app: app)),
           let log = try? read(dir.appendingPathComponent(fileName(audioSHA256: audioSHA256))) {
            return log
        }
        return TitleLabelLog(app: app, audioSHA256: audioSHA256, audioName: audioName)
    }

    public static func read(_ url: URL) throws -> TitleLabelLog {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try dec.decode(TitleLabelLog.self, from: Data(contentsOf: url))
    }

    public func write(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(self).write(to: url, options: .atomic)
    }

    /// Writes to `directory` (default: Application Support); returns the file URL.
    @discardableResult
    public func save(in directory: URL? = nil) throws -> URL {
        let dir = try directory ?? Self.directory(app: app)
        let url = dir.appendingPathComponent(Self.fileName(audioSHA256: audioSHA256))
        try write(to: url)
        return url
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
