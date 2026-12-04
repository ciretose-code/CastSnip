//
//  ContentPassEditorTests.swift
//  CastSnipTests
//
//  The Content pass in the multitrack editor: settings and the edit-cue list (empty by
//  default, saved to its own file), a run on a made-up transcript (everything off, mute
//  both tracks), switching to a time cut, nesting of short edits, the review label, and
//  Clear. Made-up words only; no audio plays and nothing is saved to the review folder.
//

import Foundation
import Testing
import AutoEditKit
@testable import CastSnip

@MainActor
struct ContentPassEditorTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-content-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func freshDefaults() -> UserDefaults {
        let name = "ContentPassEditorTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private func words(_ spec: [(String, Double, Double)]) -> [TranscriptWord] {
        spec.map { TranscriptWord(text: $0.0, start: $0.1, end: $0.2) }
    }

    /// An abandoned start, a stumble, the restart; later an edit cue on track B.
    private func transcript() -> Transcript {
        let a = words([
            (" We", 1.0, 1.2), (" were", 1.2, 1.4), (" going", 1.4, 1.6), (" to", 1.6, 1.7), (" talk", 1.7, 2.0),
            (" about", 2.0, 2.3), (" the", 2.3, 2.4), (" release,", 2.4, 2.9), (" um,", 3.6, 3.9),
            (" We", 4.6, 4.8), (" were", 4.8, 5.0), (" going", 5.0, 5.2), (" to", 5.2, 5.3), (" talk", 5.3, 5.6),
            (" about", 5.6, 5.9), (" the", 5.9, 6.0), (" new", 6.0, 6.2), (" release", 6.2, 6.6), (" today.", 6.6, 7.0),
        ])
        let b = words([(" Okay.", 9.0, 9.4), (" So", 11.0, 11.2), (" the", 11.2, 11.4), (" thing", 11.4, 11.8),
                       (" let", 12.3, 12.5), (" me", 12.5, 12.6), (" start", 12.6, 12.9), (" over.", 12.9, 13.3), (" The", 14.0, 14.2)])
        return Transcript(engine: "test", locale: "en-US", tracks: [a, b])
    }

    private func loadedModel(_ dir: URL, cues: [String] = []) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        let tone = (0..<Int(rate * 16)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let store = ContentPassStore(url: dir.appendingPathComponent("EditCues.json"), defaults: freshDefaults())
        store.cuePhrases = cues
        let model = MultitrackEditorModel()
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        model.matchesTopicsAutomatically = false
        model.fetchesArticleTitlesOnAttach = false
        model.flaggedWordsStore = FlaggedWordsStore(url: dir.appendingPathComponent("FlaggedWords.json"), defaults: freshDefaults())
        model.contentPassStore = store
        model.importTracks([a, b], restore: false)
        try await waitReady(model)
        model.useTranscriptForTesting(transcript())
        return model
    }

    private func waitReady(_ model: MultitrackEditorModel) async throws {
        for _ in 0..<400 where model.status != .ready {
            if case .failed(let m) = model.status { Issue.record("failed: \(m)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
    }

    private func content(_ model: MultitrackEditorModel) -> [ReviewEdit] {
        model.plan?.edits.filter(\.isDetectedContent) ?? []
    }

    @Test func storeDefaultsAndSavesTheCueList() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("EditCues.json")
        let defaults = freshDefaults()
        let store = ContentPassStore(url: url, defaults: defaults)
        #expect(store.cuePhrases.isEmpty, "the edit-cue list starts empty")
        #expect(store.longRestarts && store.editCues && store.sections && !store.crosstalk)
        #expect(store.unusedExamples.count == EditCueList.examples.count)
        store.add("let me start over")
        store.crosstalk = true
        #expect(ContentPassStore(url: url, defaults: defaults).cuePhrases == ["let me start over"])
        #expect(ContentPassStore(url: url, defaults: defaults).crosstalk)
        #expect(!store.unusedExamples.contains("let me start over"))
        store.remove(at: 0)
        #expect(ContentPassStore(url: url, defaults: defaults).cuePhrases.isEmpty)
        #expect(EditCueList.defaultURL.lastPathComponent == "EditCues.json")
    }

    @Test func runListsEverythingOffAsMuteBoth() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.detectContent()
        try await waitReady(model)
        let found = content(model)
        #expect(!found.isEmpty)
        #expect(found.allSatisfy { !$0.isEnabled && $0.decision == nil && $0.scope == .muteBoth })
        #expect(found.contains { $0.kind == .restart })
        // a restart proposal ending at the cue may move its start earlier; with restarts off the
        // cue starts after the last long pause (and running again keeps the restarts listed)
        let restarts = found.filter { $0.kind == .restart }.count
        model.contentPass.longRestarts = false
        model.detectContent()
        try await waitReady(model)
        #expect(content(model).filter { $0.kind == .restart }.count == restarts)
        let cue = try #require(content(model).first { $0.kind == .editCue })
        #expect(model.seconds(cue.startFrame) == 11.0)
        #expect(cue.note.hasPrefix("edit cue · "))
        // notes never carry transcript words
        #expect(found.allSatisfy { !$0.note.contains("release") && !$0.note.contains("start over") })
        #expect(model.kindFilter.isSuperset(of: MultitrackEditorModel.contentKinds))
        #expect(model.contentCount == found.count)
        #expect(model.plan?.mutes.isEmpty ?? false, "nothing is applied by the pass")

        // time cut and back
        model.setContentCut(cue.id, cut: true)
        #expect(model.plan?.edits.first { $0.id == cue.id }?.scope == .both)
        model.setContentCut(cue.id, cut: false)
        #expect(model.plan?.edits.first { $0.id == cue.id }?.scope == .muteBoth)

        // accept: mutes both tracks, saved as a positive label of its kind
        model.judge(cue.id, isFiller: true)
        #expect(model.plan?.mutes.filter { $0.kind == "editCue" }.map(\.track).sorted() == [0, 1])
        let log = ReviewLog(plan: try #require(model.plan), app: "test", exported: false)
        let rec = try #require(log.records.first { $0.id == cue.id })
        #expect(rec.kind == "editCue" && rec.label == "positive" && rec.muteBoth == true && rec.track == nil)

        // the start edge snaps back to the previous sentence start
        #expect(model.previousSentenceStart(cue).map { abs($0 - 8.9) < 1e-6 } == true)

        // running again keeps the decision; Clear removes the suggestions
        model.detectContent()
        try await waitReady(model)
        #expect(content(model).first { $0.id == cue.id }?.decision == .accepted)
        model.clearContent()
        #expect(content(model).isEmpty)
    }

    @Test func shortEditsNestUnderAContentEdit() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.detectContent()
        try await waitReady(model)
        let cue = try #require(content(model).first { $0.kind == .editCue })
        var p = try #require(model.plan)
        let inside = ReviewEdit(kind: .repeatPhrase, scope: .both, startFrame: cue.startFrame + 800, endFrame: cue.startFrame + 2400,
                                fadeFrames: 10, isEnabled: false, note: "word said twice")
        p.edits.append(inside)
        p.edits.sort { $0.startFrame < $1.startFrame }
        model.editsChanged(p, actionName: "test")
        #expect(model.plan?.edits.first { $0.id == inside.id }?.note == "word said twice, inside a suggested content edit")
        #expect(model.plan?.contentChildren(of: cue).map(\.id) == [inside.id])
        #expect(model.plan?.edits.first { $0.id == cue.id }?.note.contains("covers 1 shorter edit") == true)
    }

    @Test func acceptingAnEditStaysTightenedWhenTheNextOneIsPlayed() async throws {
        // Y accepts an edit and moves to the next one, which marks that one as played while
        // the accepted edit is still being re-tightened in the background.
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, cues: ["let me start over"])
        model.detectContent()
        try await waitReady(model)
        model.tighten()
        try await waitReady(model)
        let found = content(model)
        try #require(found.count >= 2)
        let first = found[0], next = found[1]
        let before = try #require(model.plan).outputFrames
        var accepted = try #require(model.plan)
        let i = try #require(accepted.edits.firstIndex { $0.id == first.id })
        accepted.edits[i].isEnabled = true
        accepted.edits[i].decision = .accepted
        model.editsChanged(accepted, actionName: "test")   // schedules the re-tighten
        model.markAuditioned(next.id)                       // what playing the next edit does
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let after = try #require(model.plan)
        #expect(after.edits.first { $0.id == next.id }?.auditioned == true, "the played mark is kept")
        #expect(after.edits.first { $0.id == first.id }?.isEnabled == true)
        let removed = Double(before - after.outputFrames) / after.sampleRate
        let span = Double(first.endFrame - first.startFrame) / after.sampleRate
        #expect(removed > span / 2, "Tighten closed the accepted edit's gap (removed \(removed) s of a \(span) s edit)")
    }

    @Test func nothingOnAsksForSettings() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        model.contentPass.longRestarts = false
        model.contentPass.sections = false
        model.detectContent()
        if case .failed(let m) = model.status { #expect(m.contains("Content")) } else { Issue.record("expected a hint") }
    }
}
