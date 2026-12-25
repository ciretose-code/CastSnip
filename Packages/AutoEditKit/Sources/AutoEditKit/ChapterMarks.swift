import Foundation
import CryptoKit

/// A chapter start on the edited timeline, placed like a `Move`: at the output
/// position of source frame `anchorFrame`, plus `offsetFrames` (so it can sit inside
/// inserted room). Later cuts and gaps move it with the audio around it.
///
/// Detected marks start `pending`; the user accepts or rejects them. Marks the user
/// adds are accepted from the start (`score == nil`). Only accepted marks are exported.
public struct ChapterMark: Codable, Sendable, Equatable, Identifiable {
    public enum Status: String, Codable, Sendable { case pending, accepted, rejected }

    public var id: UUID
    public var anchorFrame: Int64
    public var offsetFrames: Int64
    /// The chapter title the user typed ("" = not named yet).
    public var title: String
    /// The detector's keyword label ("Word, Word, Word"): a hint, not a title.
    public var keywords: String
    public var status: Status
    /// Boundary score from the chapter model (nil = added by the user).
    public var score: Float?
    /// Chapter model that proposed it (nil = added by the user).
    public var modelID: String?
    /// Where the detector put it (nil = added by the user). A difference from the
    /// current position is a timing correction.
    public var proposedAnchorFrame: Int64?
    public var proposedOffsetFrames: Int64?
    /// The user played from this mark at least once.
    public var auditioned: Bool

    // Episode notes (all nil when no notes are attached, and in older files)
    /// The chapter's link (ID3 CHAP WXXX): filled from the matched topic's first link
    /// unless the user typed one (`urlEdited`).
    public var url: String?
    public var urlEdited: Bool?
    /// The notes topic this chapter is about (`topicSource`: "match" = the matcher's pick,
    /// "user" = chosen from the popup; a user choice of "none" is `topicID == nil`).
    public var topicID: UUID?
    public var topicSource: String?
    /// What the matcher proposed and how sure it was (0–1), kept beside the user's choice.
    public var matchedTopicID: UUID?
    public var matchConfidence: Float?
    /// Where the title came from: "topic" (heading), "article" (the linked page's short
    /// title), "article-full" (its whole cleaned page title),
    /// "spoken" (an episode-title-style phrase said in the chapter), "typed"; and the
    /// option text as offered (the title may have been edited after).
    public var titleSource: String?
    public var titleOption: String?

    // Chapter art (nil when none was picked, and in older files)
    /// The chosen square image (a JPEG the app keeps; exported as the chapter's picture).
    public var artPath: String?
    /// Where it came from: "primary" / "secondary" (an article image), "generated", "file".
    public var artSource: String?
    /// The article image's address, for labels.
    public var artImageURL: String?

    public init(id: UUID = UUID(), anchorFrame: Int64, offsetFrames: Int64 = 0, title: String = "", keywords: String = "",
                status: Status, score: Float? = nil, modelID: String? = nil, auditioned: Bool = false) {
        self.id = id; self.anchorFrame = anchorFrame; self.offsetFrames = offsetFrames; self.title = title
        self.keywords = keywords; self.status = status; self.score = score; self.modelID = modelID; self.auditioned = auditioned
    }

    /// Record the current position as the detector's proposal.
    public mutating func markProposed() { proposedAnchorFrame = anchorFrame; proposedOffsetFrames = offsetFrames }

    public var isDetected: Bool { score != nil }
    /// Title for display and export: the user's title, else the keywords, else "Chapter".
    public var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        let k = keywords.trimmingCharacters(in: .whitespacesAndNewlines)
        return k.isEmpty ? "Chapter" : k
    }
}

/// A chapter marker in an exported file: output frame and title.
public struct ChapterCue: Sendable, Equatable {
    public var frame: Int64
    public var title: String
    /// The chapter's link (not written to WAV markers; see `ChapterSidecar`).
    public var url: String?
    /// The chapter's picture (a JPEG path; not written to WAV markers; see `ChapterSidecar`).
    public var image: String?
    /// The editor's chapter mark (nil for the synthetic Intro), so a later mix of the same
    /// edit can be matched chapter by chapter.
    public var markID: UUID?
    public init(frame: Int64, title: String, url: String? = nil, image: String? = nil, markID: UUID? = nil) {
        self.frame = frame; self.title = title; self.url = url; self.image = image; self.markID = markID
    }
}

/// Chapter starts, titles and links written next to a mixed WAV (`<mix>.chapters.json`):
/// WAV markers carry only titles, so the editor that opens the mix reads links from here.
public struct ChapterSidecar: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var start: Double
        public var title: String
        public var url: String?
        /// The episode notes topic the editor put this chapter on (nil in older files).
        public var topicID: UUID?
        /// The chapter's picture chosen in the editor (a JPEG path; nil in older files).
        public var image: String?
        /// The kept picture's contents at render time, even if its file is later replaced.
        public var imageHash: String?
        /// The editor's chapter mark id (nil for the synthetic Intro and in older files).
        public var markID: UUID?
        public init(start: Double, title: String, url: String?, topicID: UUID? = nil, image: String? = nil, markID: UUID? = nil) {
            self.start = start; self.title = title; self.url = url; self.topicID = topicID; self.image = image; self.markID = markID
            imageHash = Self.hashImage(at: image)
        }

        public static func hashImage(at path: String?) -> String? {
            path.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }.map { SHA256.hash(data: $0).description }
        }
    }
    /// The timeline actually rendered, including export-only cuts and inserted room.
    public struct Timeline: Codable, Sendable, Equatable {
        public var sampleRate: Double
        public var totalFrames: Int64
        public var segments: [Segment]
        /// Original gap IDs in rendered segment order, including gaps displaced by cuts.
        public var gapIDs: [UUID]?

        public init(plan: EditPlan) {
            sampleRate = plan.sampleRate
            totalFrames = plan.totalFrames
            segments = plan.segments
            gapIDs = plan.orderedGaps(around: plan.cuts).filter { $0.lengthFrames > 0 }.map { $0.id }
        }

        public var outputFrames: Int64 { segments.last?.outputEnd ?? 0 }

        public func anchor(at seconds: Double, in plan: EditPlan? = nil) -> (frame: Int64, offset: Int64) {
            let output = min(max(0, Int64((seconds * sampleRate).rounded())), outputFrames)
            let segment = segments.first { output < $0.outputEnd }
            if let plan, let segment, segment.isGap {
                if let gapIDs,
                   let (id, _) = zip(gapIDs, segments.filter { $0.isGap }).first(where: { $0.1 == segment }),
                   let gap = plan.gaps.first(where: { $0.id == id }),
                   let (_, target) = zip(plan.orderedGaps(around: plan.cuts).filter { $0.lengthFrames > 0 },
                                         plan.segments.filter { $0.isGap }).first(where: { $0.0.id == id }) {
                    let position = target.outputStart + min(output - segment.outputStart, target.gapFrames - 1)
                    return (gap.atFrame, position - plan.outputFrame(ofSource: gap.atFrame))
                }
                // Older timelines did not record gap IDs. Match a surviving insertion by its boundary.
                if gapIDs == nil {
                    let originals = segments.filter { $0.isGap && $0.sourceStart == segment.sourceStart }
                    let candidates = plan.segments.filter { $0.isGap && $0.sourceStart == segment.sourceStart }
                    if originals.count == candidates.count,
                       let index = originals.firstIndex(of: segment) {
                        let target = candidates[index]
                        let position = target.outputStart + min(output - segment.outputStart, target.gapFrames - 1)
                        return (target.sourceStart, position - plan.outputFrame(ofSource: target.sourceStart))
                    }
                }
                // Removed room has no remaining offset. Place the chapter at its source boundary.
                return (segment.sourceStart, 0)
            }
            let source = segment.map { $0.sourceStart + ($0.isGap ? 0 : output - $0.outputStart) } ?? totalFrames
            let mapped = segments.first { !$0.isGap && source < $0.sourceEnd }
                .map { $0.outputStart + max(0, source - $0.sourceStart) } ?? outputFrames
            return (source, output - mapped)
        }
    }

    public var format = "autoedit-chapters"
    public var formatVersion = 1
    public var chapters: [Entry]
    /// The edit's episode notes (with fetched article titles), so the main window can offer
    /// the same chapter title options without attaching them again (nil in older files).
    public var notes: EpisodeNotes?
    public var timeline: Timeline?
    /// Marks before export-only processing, for detecting concurrent changes to the edit.
    public var editorChapters: [ChapterMark]?
    public var mixID: UUID?
    /// Original render duration retained when an older mix is encoded to MP3.
    public var mixDuration: Double?

    public init(cues: [ChapterCue], sampleRate: Double) {
        chapters = cues.map { Entry(start: Double($0.frame) / sampleRate, title: $0.title, url: $0.url, image: $0.image, markID: $0.markID) }
    }

    /// The mix's markers plus each accepted chapter's topic and the notes.
    public init(plan: EditPlan, cues: [ChapterCue], notes: EpisodeNotes?) {
        self.init(cues: cues, sampleRate: plan.sampleRate)
        self.notes = notes
        timeline = Timeline(plan: plan)
        editorChapters = plan.chapters
        mixID = UUID()
        guard notes != nil else { return }
        var topics: [Int64: UUID] = [:]
        for m in plan.sortedChapters where m.status == .accepted {
            if let t = m.topicID, topics[plan.outputFrame(of: m)] == nil { topics[plan.outputFrame(of: m)] = t }
        }
        for (i, c) in cues.enumerated() { chapters[i].topicID = topics[c.frame] }
    }

    public static func url(forMix mix: URL) -> URL { mix.deletingPathExtension().appendingPathExtension("chapters.json") }

    /// The edit's transcript on the mix's timeline (`<mix>.transcript.json`, an AutoEditChapters `ChapterTranscript`).
    public static func transcriptURL(forMix mix: URL) -> URL { mix.deletingPathExtension().appendingPathExtension("transcript.json") }

    /// The entry starting at `seconds` (within `tolerance`), if any.
    public func entry(near seconds: Double, tolerance: Double = 0.05) -> Entry? {
        chapters.filter { abs($0.start - seconds) <= tolerance }.min { abs($0.start - seconds) < abs($1.start - seconds) }
    }

    public func write(to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: url, options: .atomic)
    }

    public static func read(_ url: URL) throws -> ChapterSidecar {
        try JSONDecoder().decode(ChapterSidecar.self, from: Data(contentsOf: url))
    }

    /// The link for a chapter starting at `seconds` (within `tolerance`), if any.
    public func url(near seconds: Double, tolerance: Double = 0.05) -> String? {
        chapters.filter { abs($0.start - seconds) <= tolerance }.min { abs($0.start - seconds) < abs($1.start - seconds) }?
            .url.flatMap { $0.isEmpty ? nil : $0 }
    }
}

extension EditPlan {
    /// Output frame of a chapter mark (follows cuts and gaps).
    public func outputFrame(of mark: ChapterMark) -> Int64 {
        min(max(0, outputFrame(ofSource: mark.anchorFrame) + mark.offsetFrames), outputFrames)
    }

    /// Output frame where the detector proposed the mark (nil for user marks).
    public func proposedOutputFrame(of mark: ChapterMark) -> Int64? {
        guard let a = mark.proposedAnchorFrame else { return nil }
        return min(max(0, outputFrame(ofSource: a) + (mark.proposedOffsetFrames ?? 0)), outputFrames)
    }

    /// A chapter mark positioned at output frame `o`.
    public func placing(_ mark: ChapterMark, atOutput o: Int64) -> ChapterMark {
        var m = mark
        let (a, off) = anchor(forOutput: min(max(0, o), outputFrames))
        m.anchorFrame = a; m.offsetFrames = off
        return m
    }

    /// Chapters in time order.
    public var sortedChapters: [ChapterMark] {
        chapters.sorted { (outputFrame(of: $0), $0.id.uuidString) < (outputFrame(of: $1), $1.id.uuidString) }
    }

    /// The markers an export writes: accepted chapters in output frames, in time order.
    /// When the first one starts after `introSeconds`, an "Intro" marker at 0 comes first
    /// (podcast chapters cover the whole episode).
    public func chapterCues(introTitle: String = "Intro", introSeconds: Double = 1) -> [ChapterCue] {
        var cues = sortedChapters.filter { $0.status == .accepted }.map { ChapterCue(frame: outputFrame(of: $0), title: $0.displayTitle,
                                                                                        url: $0.url.flatMap { $0.isEmpty ? nil : $0 },
                                                                                        image: $0.artPath, markID: $0.id) }
        // two marks at the same frame: keep the first
        var seen = Set<Int64>()
        cues = cues.filter { seen.insert($0.frame).inserted }
        if let first = cues.first, Double(first.frame) / sampleRate > introSeconds {
            cues.insert(ChapterCue(frame: 0, title: introTitle), at: 0)
        }
        return cues
    }
}

/// RIFF `cue ` + `LIST`/`adtl` `labl` chunks: the standard WAV markers most editors
/// (and CastSnip's marker importer) read as chapters.
public enum WAVCueChunks {
    /// Append marker chunks to a finished WAV file and fix the RIFF size.
    public static func append(_ cues: [ChapterCue], to url: URL) throws {
        guard !cues.isEmpty else { return }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 12), header.count == 12,
              String(bytes: header[0..<4], encoding: .ascii) == "RIFF",
              String(bytes: header[8..<12], encoding: .ascii) == "WAVE" else {
            throw AudioError.conversion("not a RIFF WAVE file: \(url.lastPathComponent)")
        }
        var end = try handle.seekToEnd()
        if end % 2 == 1 { try handle.write(contentsOf: Data([0])); end += 1 }   // chunks start on even offsets
        let chunks = data(for: cues)
        try handle.write(contentsOf: chunks)
        let riffSize = end + UInt64(chunks.count) - 8
        guard riffSize <= UInt64(UInt32.max) else { throw AudioError.conversion("WAV file too large for markers") }
        try handle.seek(toOffset: 4)
        try handle.write(contentsOf: le32(UInt32(riffSize)))
    }

    /// The two chunks for `cues` (cue IDs 1...n).
    public static func data(for cues: [ChapterCue]) -> Data {
        var cue = Data()
        cue += le32(UInt32(cues.count))
        for (i, c) in cues.enumerated() {
            let frame = UInt32(clamping: max(0, c.frame))
            cue += le32(UInt32(i + 1))          // dwName
            cue += le32(frame)                  // dwPosition
            cue += Data("data".utf8)            // fccChunk
            cue += le32(0)                      // dwChunkStart
            cue += le32(0)                      // dwBlockStart
            cue += le32(frame)                  // dwSampleOffset
        }
        var adtl = Data("adtl".utf8)
        for (i, c) in cues.enumerated() {
            var text = Data(c.title.utf8)
            text.append(0)
            var labl = le32(UInt32(i + 1)) + text
            let size = labl.count
            if labl.count % 2 == 1 { labl.append(0) }
            adtl += Data("labl".utf8) + le32(UInt32(size)) + labl
        }
        return Data("cue ".utf8) + le32(UInt32(cue.count)) + cue + Data("LIST".utf8) + le32(UInt32(adtl.count)) + adtl
    }

    /// Read markers back (frame, title) from a WAV file (tests and tools).
    public static func read(_ url: URL) throws -> [ChapterCue] {
        let d = try Data(contentsOf: url)
        guard d.count >= 12 else { return [] }
        var frames: [UInt32: Int64] = [:], titles: [UInt32: String] = [:]
        var off = 12
        while off + 8 <= d.count {
            let id = String(bytes: d[off..<off + 4], encoding: .ascii) ?? ""
            let size = Int(u32(d, off + 4))
            let body = off + 8
            guard body + size <= d.count else { break }
            if id == "cue " {
                let n = Int(u32(d, body))
                for k in 0..<n where body + 4 + 24 * (k + 1) <= d.count {
                    let p = body + 4 + 24 * k
                    frames[u32(d, p)] = Int64(u32(d, p + 20))
                }
            } else if id == "LIST", size >= 4, String(bytes: d[body..<body + 4], encoding: .ascii) == "adtl" {
                var q = body + 4
                while q + 8 <= body + size {
                    let sub = String(bytes: d[q..<q + 4], encoding: .ascii) ?? ""
                    let n = Int(u32(d, q + 4))
                    if sub == "labl", n >= 4, q + 8 + n <= d.count {
                        let text = d[(q + 12)..<(q + 8 + n)].prefix { $0 != 0 }
                        titles[u32(d, q + 8)] = String(decoding: text, as: UTF8.self)
                    }
                    q += 8 + n + (n % 2)
                }
            }
            off = body + size + (size % 2)
        }
        return frames.sorted { $0.value < $1.value }.map { ChapterCue(frame: $0.value, title: titles[$0.key] ?? "") }
    }

    private static func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    private static func u32(_ d: Data, _ i: Int) -> UInt32 {
        UInt32(d[d.startIndex + i]) | UInt32(d[d.startIndex + i + 1]) << 8 | UInt32(d[d.startIndex + i + 2]) << 16 | UInt32(d[d.startIndex + i + 3]) << 24
    }
}
