import Foundation

/// Review state for one episode's suggestions: which one is selected, and the
/// accept / reject / nudge decisions. Pure logic (the app owns playback and chapters).
public struct ChapterReviewSession: Sendable, Equatable {
    public private(set) var log: ChapterReviewLog
    public var selectedID: UUID?

    public init(log: ChapterReviewLog) {
        self.log = log
        selectedID = log.records.sorted { $0.finalTime < $1.finalTime }.first { $0.status == .pending }?.id
    }

    /// All records in time order.
    public var records: [ChapterReviewLog.Record] { log.records.sorted { $0.finalTime < $1.finalTime } }
    public var pending: [ChapterReviewLog.Record] { records.filter { $0.status == .pending } }
    public var selected: ChapterReviewLog.Record? { selectedID.flatMap(record) }

    public func record(_ id: UUID) -> ChapterReviewLog.Record? { log.records.first { $0.id == id } }

    /// The next/previous record after the selection (or after `time` when nothing is
    /// selected). `pendingOnly` skips decided ones.
    public func neighbor(forward: Bool, pendingOnly: Bool = false, from time: Double? = nil) -> ChapterReviewLog.Record? {
        let all = records
        let list = pendingOnly ? pending : all
        guard !list.isEmpty else { return nil }
        if let sel = selectedID, let at = all.firstIndex(where: { $0.id == sel }) {
            // walk the full time order from the selection, keeping only eligible records
            let ids = Set(list.map(\.id))
            let rest = forward ? Array(all[(at + 1)...]) : Array(all[..<at].reversed())
            return rest.first { ids.contains($0.id) }
        }
        guard let time else { return forward ? list.first : list.last }
        return forward ? list.first { $0.finalTime > time } : list.last { $0.finalTime < time }
    }

    @discardableResult
    public mutating func select(forward: Bool, pendingOnly: Bool = false, from time: Double? = nil) -> ChapterReviewLog.Record? {
        guard let r = neighbor(forward: forward, pendingOnly: pendingOnly, from: time) else { return nil }
        selectedID = r.id
        return r
    }

    private mutating func update(_ id: UUID, now: Date, _ change: (inout ChapterReviewLog.Record) -> Void) {
        guard let i = log.records.firstIndex(where: { $0.id == id }) else { return }
        change(&log.records[i])
        log.updated = now
    }

    public mutating func markAuditioned(_ id: UUID, now: Date = Date()) {
        update(id, now: now) { $0.auditioned = true }
    }

    public mutating func accept(_ id: UUID, title: String? = nil, now: Date = Date()) {
        update(id, now: now) { $0.status = .accepted; $0.decided = now; if let title { $0.finalTitle = title } }
    }

    public mutating func reject(_ id: UUID, now: Date = Date()) {
        update(id, now: now) { $0.status = .rejected; $0.decided = now }
    }

    /// Back to undecided (e.g. the accepted chapter was deleted, or an undo).
    public mutating func reopen(_ id: UUID, now: Date = Date()) {
        update(id, now: now) { $0.status = .pending; $0.decided = nil }
    }

    /// Move a suggestion to `time` (clamped to the episode), e.g. a nudge or a drag.
    public mutating func move(_ id: UUID, to time: Double, now: Date = Date()) {
        let t = min(max(time, 0), max(log.duration, 0))
        update(id, now: now) { $0.finalTime = t }
    }

    public mutating func nudge(_ id: UUID, by seconds: Double, now: Date = Date()) {
        guard let r = record(id) else { return }
        move(id, to: r.finalTime + seconds, now: now)
    }

    public mutating func rename(_ id: UUID, to title: String, now: Date = Date()) {
        update(id, now: now) { $0.finalTitle = title }
    }

    /// Snapshot of the document's real chapters (for misses: starts nobody suggested).
    public mutating func setChapters(_ marks: [ChapterReviewLog.Mark], now: Date = Date()) {
        guard marks != log.chapters else { return }
        log.chapters = marks
        log.updated = now
    }
}
