import Testing
import AppKit
import Foundation
import AutoEditKit
@testable import CastSnip

/// Back from the metadata window to the multitrack edit, and re-mixes keep what was typed.
struct MixOriginTests {
    private func isolatedDefaults() -> UserDefaults {
        let suite = "CastSnip.MixOriginTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    private func savedEdit(_ a: String, _ b: String, sha: String) -> MultitrackEditorModel.SavedEdit {
        // SourceInfo has no public initializer: decode it as a review log stores it
        func source(_ name: String, _ s: String) -> SourceInfo {
            let json = #"{"path":"/eps/\#(name).mp3","sha256":"\#(s)","sampleRate":48000,"frames":48000}"#
            return try! JSONDecoder().decode(SourceInfo.self, from: Data(json.utf8))
        }
        let sources = [source(a, sha + "a"), source(b, sha + "b")]
        let plan = EditPlan(sources: sources, settings: AutoEditSettings(), totalFrames: 48000)
        let log = ReviewLog(plan: plan, app: "CastSnip", exported: true)
        return .init(url: URL(fileURLWithPath: "/reviews/" + ReviewLog.fileName(for: sources)), log: log)
    }

    @Test func originFollowsTheMixToItsMP3() {
        let d = isolatedDefaults()
        let mix = URL(fileURLWithPath: "/mixes/mostlysecurity468.wav")
        let mp3 = URL(fileURLWithPath: "/eps/468/mostlysecurity468.mp3")
        #expect(MixOrigin.review(for: mix, defaults: d) == nil)
        MixOrigin.record(file: mix, review: "review-x-y.json", defaults: d)
        MixOrigin.carry(from: mix, to: mp3, defaults: d)
        #expect(MixOrigin.review(for: mp3, defaults: d) == "review-x-y.json")
        // a file not from an edit carries nothing
        MixOrigin.carry(from: URL(fileURLWithPath: "/other.wav"), to: URL(fileURLWithPath: "/other.mp3"), defaults: d)
        #expect(MixOrigin.review(for: URL(fileURLWithPath: "/other.mp3"), defaults: d) == nil)
    }

    @Test func savedEditByOriginElseByEpisodeNumber() {
        let d = isolatedDefaults()
        let e468 = savedEdit("jon_episode_468", "mostly_eric_468", sha: "1111")
        let e467 = savedEdit("jon_episode_467", "mostly_eric_467", sha: "2222")
        let edits = [e468, e467]
        // no recorded origin (files made before origins were recorded): the edit with the same episode number
        #expect(MixOrigin.savedEdit(for: URL(fileURLWithPath: "/eps/468/mostlysecurity468.mp3"), in: edits, defaults: d)?.url == e468.url)
        #expect(MixOrigin.savedEdit(for: URL(fileURLWithPath: "/x/notes.mp3"), in: edits, defaults: d) == nil)
        // a recorded origin wins over the number
        let mix = URL(fileURLWithPath: "/mixes/mostlysecurity468.wav")
        MixOrigin.record(file: mix, review: e467.url.lastPathComponent, defaults: d)
        #expect(MixOrigin.savedEdit(for: mix, in: edits, defaults: d)?.url == e467.url)
        // two edits of the same episode: ambiguous without an origin
        let again = savedEdit("jon_episode_468", "mostly_eric_468", sha: "3333")
        #expect(MixOrigin.savedEdit(for: URL(fileURLWithPath: "/eps/mostlysecurity468.mp3"), in: [e468, again], defaults: d) == nil)
    }

    private func chapter(_ title: String, _ ms: UInt32, url: String = "") -> Chapter {
        Chapter(title: title, url: url, startTime: ms)
    }

    private func image() -> NSImage {
        let i = NSImage(size: NSSize(width: 4, height: 4))
        i.lockFocus(); NSColor.red.setFill(); NSRect(x: 0, y: 0, width: 4, height: 4).fill(); i.unlockFocus()
        return i
    }

    /// The previous mix had metadata typed in the main window; the edit then cut time before
    /// chapter 2 (its start moves 40 s) and renamed chapter 3 in the editor.
    @Test func remixCarriesTypedMetadataByChapterMark() {
        let bees = UUID(), mars = UUID(), cats = UUID()
        let oldSidecar = ChapterSidecar(cues: [ChapterCue(frame: 0, title: "Intro"),
                                               ChapterCue(frame: 100_000, title: "bees", markID: bees),
                                               ChapterCue(frame: 200_000, title: "mars", url: "https://mars.example", markID: mars),
                                               ChapterCue(frame: 300_000, title: "cats", markID: cats)], sampleRate: 1000)
        let old = Podcast()
        old.title = "Porcupines Collect Bones"; old.summary = "Plain paragraph."; old.artist = "Eric and Jon"
        old.logo = image()
        let art = image()
        old.chapters = [chapter("Intro", 0), chapter("Killer Bees", 100_000, url: "https://bees.example"),
                        chapter("Mars Rover Radio", 200_000, url: "https://mars.example"), chapter("Cats", 300_000),
                        chapter("Typed Here Only", 350_000)]
        old.chapters[1].image = art
        let snapshot = MixMetadataSnapshot(podcast: old, previousSidecar: oldSidecar)

        // the new mix: chapter 2+ start 40 s earlier; "cats" was renamed in the editor
        let newSidecar = ChapterSidecar(cues: [ChapterCue(frame: 0, title: "Intro"),
                                               ChapterCue(frame: 60_000, title: "bees", markID: bees),
                                               ChapterCue(frame: 160_000, title: "mars", url: "https://mars.example", markID: mars),
                                               ChapterCue(frame: 260_000, title: "Cat Videos", markID: cats)], sampleRate: 1000)
        let new = Podcast()
        new.title = ""; new.artist = "Eric Wuehler and Jon King"
        new.chapters = [chapter("Intro", 0), chapter("bees", 60_000), chapter("mars", 160_000, url: "https://mars.example"),
                        chapter("Cat Videos", 260_000)]
        let outcome = snapshot.apply(to: new, newSidecar: newSidecar)

        #expect(new.title == "Porcupines Collect Bones")
        #expect(new.summary == "Plain paragraph.")
        #expect(new.artist == "Eric and Jon")
        #expect(new.logo != nil)
        #expect(new.chapters.map(\.title) == ["Intro", "Killer Bees", "Mars Rover Radio", "Cat Videos"])
        #expect(new.chapters[1].url == "https://bees.example")
        #expect(new.chapters[1].image === art)
        #expect(outcome.matched == 4)
        // the chapter typed only in the main window has no place: reported, not dropped silently
        #expect(outcome.unmatched.map(\.title) == ["Typed Here Only"])
        #expect(outcome.note?.contains("Typed Here Only") == true)
        #expect(outcome.note?.contains("5:50") == true)
    }

    @Test func remixWithNothingLostHasNoNote() {
        let id = UUID()
        let side = ChapterSidecar(cues: [ChapterCue(frame: 0, title: "Intro"), ChapterCue(frame: 5000, title: "a", markID: id)], sampleRate: 1000)
        let old = Podcast(); old.chapters = [chapter("Intro", 0), chapter("Alpha", 5000)]
        let new = Podcast(); new.chapters = [chapter("Intro", 0), chapter("a", 7000)]
        let moved = ChapterSidecar(cues: [ChapterCue(frame: 0, title: "Intro"), ChapterCue(frame: 7000, title: "a", markID: id)], sampleRate: 1000)
        let outcome = MixMetadataSnapshot(podcast: old, previousSidecar: side).apply(to: new, newSidecar: moved)
        #expect(new.chapters.map(\.title) == ["Intro", "Alpha"])
        #expect(outcome.note == nil)
    }
}
