import XCTest
@testable import AutoEditKit

final class ChapterMarkTests: XCTestCase {
    func plan(_ frames: Int64 = 10_000, rate: Double = 1000) -> EditPlan {
        EditPlan(sources: [SourceInfo(path: "a", sha256: "", sampleRate: rate, frames: frames),
                           SourceInfo(path: "b", sha256: "", sampleRate: rate, frames: frames)],
                 settings: AutoEditSettings(), totalFrames: frames)
    }

    func testAnchorsFollowLaterCutsAndGaps() {
        var p = plan()
        let m = p.placing(ChapterMark(anchorFrame: 0, status: .accepted), atOutput: 6000)
        p.chapters = [m]
        XCTAssertEqual(p.outputFrame(of: m), 6000)
        // a cut before the mark pulls it earlier by the cut's length
        p.edits = [ReviewEdit(kind: .manual, scope: .both, startFrame: 1000, endFrame: 2500, fadeFrames: 10, isEnabled: true)]
        p.updateSegments()
        XCTAssertEqual(p.outputFrame(of: m), 4500)
        // inserted room before it pushes it later
        p.gaps = [Gap(atFrame: 500, lengthFrames: 700)]
        p.updateSegments()
        XCTAssertEqual(p.outputFrame(of: m), 5200)
        // a cut after it changes nothing
        p.tightenCuts = [Cut(startFrame: 8000, endFrame: 9000)]
        p.updateSegments()
        XCTAssertEqual(p.outputFrame(of: m), 5200)
        // a cut over it: the mark lands where the audio resumes
        p.tightenCuts = [Cut(startFrame: 5500, endFrame: 6500)]
        p.updateSegments()
        XCTAssertEqual(p.outputFrame(of: m), p.outputFrame(ofSource: 6500))
    }

    func testMarkInsideInsertedRoomKeepsItsOffset() {
        var p = plan()
        p.gaps = [Gap(atFrame: 3000, lengthFrames: 1000)]
        p.updateSegments()
        let m = p.placing(ChapterMark(anchorFrame: 0, status: .accepted), atOutput: 3400)
        XCTAssertEqual(p.outputFrame(of: m), 3400)
        p.tightenCuts = [Cut(startFrame: 1000, endFrame: 1500)]
        p.updateSegments()
        XCTAssertEqual(p.outputFrame(of: m), 2900)
    }

    func testCuesAreAcceptedOnlyWithIntro() {
        var p = plan()
        var a = p.placing(ChapterMark(anchorFrame: 0, title: "Bees", keywords: "Hive, Honey", status: .accepted), atOutput: 5000)
        let pending = p.placing(ChapterMark(anchorFrame: 0, keywords: "X", status: .pending, score: 0.9), atOutput: 3000)
        let rejected = p.placing(ChapterMark(anchorFrame: 0, status: .rejected, score: 0.8), atOutput: 4000)
        var unnamed = p.placing(ChapterMark(anchorFrame: 0, keywords: "Mars, Rover", status: .accepted, score: 0.7), atOutput: 8000)
        p.chapters = [unnamed, a, pending, rejected]
        XCTAssertEqual(p.chapterCues(), [ChapterCue(frame: 0, title: "Intro"), ChapterCue(frame: 5000, title: "Bees", markID: a.id),
                                         ChapterCue(frame: 8000, title: "Mars, Rover", markID: unnamed.id)])
        // the sidecar keeps each chapter's mark id, so a later mix of the edit can be matched
        let side = ChapterSidecar(cues: p.chapterCues(), sampleRate: p.sampleRate)
        XCTAssertEqual(side.chapters.map(\.markID), [nil, a.id, unnamed.id])
        let decoded = try? JSONDecoder().decode(ChapterSidecar.self, from: JSONEncoder().encode(side))
        XCTAssertEqual(decoded?.chapters.map(\.markID), [nil, a.id, unnamed.id])
        a = p.placing(a, atOutput: 0); unnamed.title = "Space"
        p.chapters = [a, unnamed]
        XCTAssertEqual(p.chapterCues().map(\.title), ["Bees", "Space"])   // no intro when one starts at 0
    }

    func testSidecarTimelineMapsTheRenderedCutsAndRoom() throws {
        var p = plan()
        p.gaps = [Gap(atFrame: 5000, lengthFrames: 1000)]
        p.edits = [ReviewEdit(kind: .manual, scope: .both, startFrame: 1000, endFrame: 3000, fadeFrames: 10, isEnabled: true)]
        p.updateSegments()
        XCTAssertEqual(p.outputFrames, 9000)
        let sidecar = ChapterSidecar(plan: p, cues: [], notes: nil)
        let decoded = try JSONDecoder().decode(ChapterSidecar.self, from: JSONEncoder().encode(sidecar))
        let timeline = try XCTUnwrap(decoded.timeline)
        let anchor = timeline.anchor(at: 3.25)
        XCTAssertEqual(anchor.frame, 5000)
        XCTAssertEqual(anchor.offset, -750)
        XCTAssertEqual(timeline.anchor(at: 6).frame, 7000)
        let old = ChapterSidecar(cues: [], sampleRate: p.sampleRate)
        let older = try JSONDecoder().decode(ChapterSidecar.self, from: JSONEncoder().encode(old))
        XCTAssertNil(older.timeline)
    }

    func testSidecarTimelineResolvesDisplacedRoomAfterCutIsUndone() throws {
        var p = plan(20_000)
        let gap = Gap(atFrame: 9000, lengthFrames: 2000)
        p.gaps = [gap]
        p.tightenCuts = [Cut(startFrame: 8000, endFrame: 10000)]
        p.updateSegments()
        let renderedRoom = try XCTUnwrap(p.segments.first { $0.isGap })
        XCTAssertEqual(renderedRoom.sourceStart, 10000)
        XCTAssertEqual(renderedRoom.outputStart, 8000)
        XCTAssertNotEqual(renderedRoom.sourceStart, gap.atFrame)
        let sidecar = ChapterSidecar(plan: p, cues: [], notes: nil)
        let decoded = try JSONDecoder().decode(ChapterSidecar.self, from: JSONEncoder().encode(sidecar))
        let timeline = try XCTUnwrap(decoded.timeline)
        p.tightenCuts = []
        p.updateSegments()
        let anchor = timeline.anchor(at: 8.25, in: p)
        let chapter = ChapterMark(anchorFrame: anchor.frame, offsetFrames: anchor.offset, status: .accepted)
        XCTAssertEqual(anchor.frame, gap.atFrame)
        XCTAssertEqual(p.outputFrame(of: chapter), 9250)
    }

    func testSidecarTimelineAnchorsRemovedRoomAtItsBoundary() throws {
        var p = plan(20_000)
        p.gaps = [Gap(atFrame: 9000, lengthFrames: 2000)]
        p.updateSegments()
        let timeline = ChapterSidecar.Timeline(plan: p)
        let original = timeline.anchor(at: 9.25)
        XCTAssertEqual(original.frame, 9000)
        XCTAssertEqual(original.offset, -1750)
        p.gaps = []
        p.updateSegments()
        XCTAssertFalse(p.segments.contains { $0.isGap })
        let anchor = timeline.anchor(at: 9.25, in: p)
        let chapter = ChapterMark(anchorFrame: anchor.frame, offsetFrames: anchor.offset, status: .accepted)
        XCTAssertEqual(anchor.frame, 9000)
        XCTAssertEqual(anchor.offset, 0)
        XCTAssertEqual(p.outputFrame(of: chapter), 9000)
    }

    func testLegacySidecarTimelineKeepsAdjacentRoom() throws {
        var p = plan(20_000)
        p.gaps = [Gap(atFrame: 9000, lengthFrames: 1000), Gap(atFrame: 9000, lengthFrames: 1000)]
        p.updateSegments()
        var timeline = ChapterSidecar.Timeline(plan: p)
        timeline.gapIDs = nil
        let room = p.segments.filter { $0.isGap && $0.sourceStart == 9000 }
        XCTAssertEqual(room.count, 2)
        XCTAssertEqual(room.map { $0.outputStart }, [9000, 10000])
        XCTAssertNil(timeline.gapIDs)
        for seconds in [9.25, 10.25] {
            let anchor = timeline.anchor(at: seconds, in: p)
            let chapter = ChapterMark(anchorFrame: anchor.frame, offsetFrames: anchor.offset, status: .accepted)
            XCTAssertEqual(anchor.frame, 9000)
            XCTAssertEqual(p.outputFrame(of: chapter), Int64(seconds * p.sampleRate))
        }
    }

    func testWAVCueChunksRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let cues = [ChapterCue(frame: 0, title: "Intro"), ChapterCue(frame: 12_345, title: "Bees & Honey"),
                    ChapterCue(frame: 40_000, title: "Café")]  // odd/even label lengths, UTF-8
        let samples = (0..<48_001).map { Float(sin(Double($0) / 10)) * 0.1 }
        try AutoEditSession.writeWAV(samples, rate: 16000, to: url, cues: cues)
        XCTAssertEqual(try WAVCueChunks.read(url), cues)
        // still a valid audio file with the same samples
        let decoded = try AudioIO.decodeMono(url)
        XCTAssertEqual(decoded.samples.count, samples.count)
        XCTAssertEqual(decoded.samples[100], samples[100], accuracy: 1e-6)
        // RIFF size covers the whole file
        let d = try Data(contentsOf: url)
        let riff = d[4..<8].enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
        XCTAssertEqual(riff + 8, d.count)
    }

    func testRenderWritesAcceptedChaptersInOutputFrames() throws {
        let rate = 16000.0
        let a = (0..<64000).map { Float(0.3 * sin(2 * Double.pi * 200 * Double($0) / rate)) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ua = dir.appendingPathComponent("a.wav"), ub = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(a, rate: rate, to: ua)
        try AutoEditSession.writeWAV(a, rate: rate, to: ub)
        let s = try AutoEditSession.forTesting(tracks: [ua, ub])
        var p = s.rawPlan(AutoEditSettings())
        let mark = p.placing(ChapterMark(anchorFrame: 0, title: "Second", status: .accepted), atOutput: 40000)
        p.chapters = [mark]
        p.edits = [ReviewEdit(kind: .manual, scope: .both, startFrame: 8000, endFrame: 16000, fadeFrames: 10, isEnabled: true)]
        p.updateSegments()
        let mix = dir.appendingPathComponent("mix.wav")
        _ = try s.render(p, to: .mix(url: mix))
        XCTAssertEqual(try WAVCueChunks.read(mix), [ChapterCue(frame: 0, title: "Intro"), ChapterCue(frame: 32000, title: "Second")])
        let report = try s.render(p, to: .twoTracks(directory: dir))
        for f in report.files { XCTAssertEqual(try WAVCueChunks.read(URL(fileURLWithPath: f)).map(\.frame), [0, 32000]) }
    }

    func testChaptersSaveRestoreAndOldFilesDecode() throws {
        let rate = 16000.0
        let a = (0..<64000).map { Float(0.3 * sin(2 * Double.pi * 200 * Double($0) / rate)) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ua = dir.appendingPathComponent("a.wav"), ub = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(a, rate: rate, to: ua)
        try AutoEditSession.writeWAV(a, rate: rate, to: ub)
        let s = try AutoEditSession.forTesting(tracks: [ua, ub])
        var p = s.rawPlan(AutoEditSettings())
        var detected = p.placing(ChapterMark(anchorFrame: 0, keywords: "Bees", status: .pending, score: 0.9, modelID: "m"), atOutput: 20000)
        detected.markProposed()
        detected = p.placing(detected, atOutput: 24000)   // the user nudged it
        detected.status = .accepted; detected.title = "Bees"
        var rejected = p.placing(ChapterMark(anchorFrame: 0, status: .pending, score: 0.6, modelID: "m"), atOutput: 40000)
        rejected.status = .rejected
        let added = p.placing(ChapterMark(anchorFrame: 0, title: "Mine", status: .accepted), atOutput: 50000)
        p.chapters = [detected, rejected, added]
        let log = ReviewLog(plan: p, app: "test", exported: true)
        let byID = Dictionary(uniqueKeysWithValues: (log.chapters ?? []).map { ($0.id, $0) })
        XCTAssertEqual(byID[detected.id]?.label, "accepted")
        XCTAssertEqual(byID[detected.id]?.moved, true)
        XCTAssertEqual(byID[detected.id]?.outputSeconds ?? 0, 1.5, accuracy: 1e-9)
        XCTAssertEqual(byID[detected.id]?.proposedOutputSeconds ?? 0, 1.25, accuracy: 1e-9)
        XCTAssertEqual(byID[rejected.id]?.label, "rejected")
        XCTAssertEqual(byID[added.id]?.label, "user_added")
        let url = dir.appendingPathComponent("review.json")
        try log.write(to: url)
        let restored = try s.restore(ReviewLog.read(url))
        XCTAssertEqual(Set(restored.chapters.map(\.id)), Set(p.chapters.map(\.id)))
        for m in p.chapters { XCTAssertEqual(restored.chapters.first { $0.id == m.id }, m) }

        // a file written before chapters (no "chapters" key) still decodes and restores
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        json.removeValue(forKey: "chapters")
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        let old = try ReviewLog.read(url)
        XCTAssertNil(old.chapters)
        XCTAssertEqual(try s.restore(old).chapters, [])
    }

    func testRestoringDuplicateChapterIDsPreservesBothChapters() throws {
        var p = plan()
        let first = ChapterMark(anchorFrame: 1000, title: "First", status: .accepted)
        var duplicate = ChapterMark(id: first.id, anchorFrame: 2000, title: "Second", status: .pending, score: 0.8)
        duplicate.url = "https://example.org/chapter"
        let third = ChapterMark(anchorFrame: 3000, title: "Third", status: .accepted)
        p.chapters = [first, duplicate, third]
        let data = try JSONEncoder().encode(ReviewLog(plan: p, app: "test", exported: false))
        let saved = try JSONDecoder().decode(ReviewLog.self, from: data)
        let records = try XCTUnwrap(saved.chapters)
        XCTAssertEqual(records.map { $0.id }, [first.id, first.id, third.id])

        let restored = saved.restoredChapters()
        XCTAssertEqual(restored.count, 3)
        XCTAssertEqual(Set(restored.map { $0.id }).count, 3)
        XCTAssertEqual(restored.first, first)
        XCTAssertEqual(restored.last, third)
        let second = try XCTUnwrap(restored.first { $0.title == duplicate.title })
        XCTAssertNotEqual(second.id, first.id)
        duplicate.id = second.id
        XCTAssertEqual(second, duplicate)
        XCTAssertEqual(saved.restoredChapters(), restored, "every read gives the same IDs")
    }

    func testChapterArtSurvivesReviewLogRoundTrip() throws {
        var p = plan()
        var mark = ChapterMark(anchorFrame: 1000, title: "Topic", status: .accepted)
        mark.artPath = "/art/chapter.jpg"
        mark.artSource = "file"
        mark.artImageURL = "https://example.com/picture.jpg"
        p.chapters = [mark]
        XCTAssertNotNil(p.chapters.first?.artPath)
        let data = try JSONEncoder().encode(ReviewLog(plan: p, app: "test", exported: true))
        let log = try JSONDecoder().decode(ReviewLog.self, from: data)
        XCTAssertEqual(log.restoredChapters(), [mark])
        var older = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var records = try XCTUnwrap(older["chapters"] as? [[String: Any]])
        records[0].removeValue(forKey: "artPath")
        records[0].removeValue(forKey: "artSource")
        records[0].removeValue(forKey: "artImageURL")
        older["chapters"] = records
        older.removeValue(forKey: "chapterArtSaved")
        let old = try JSONDecoder().decode(ReviewLog.self, from: JSONSerialization.data(withJSONObject: older))
        XCTAssertNil(old.restoredChapters().first?.artPath)
        XCTAssertNil(old.chapterArtSaved)
    }

    func testPlanCopiesCarryChaptersForUndo() {
        var p = plan()
        let before = p
        p.chapters = [p.placing(ChapterMark(anchorFrame: 0, status: .accepted), atOutput: 100)]
        XCTAssertTrue(before.chapters.isEmpty)   // an undo snapshot is unaffected by later changes
        XCTAssertEqual(p.chapters.count, 1)
    }
}
