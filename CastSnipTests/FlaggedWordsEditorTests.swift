//
//  FlaggedWordsEditorTests.swift
//  CastSnipTests
//
//  Flagged Words in the multitrack editor: the list saved to its own file, the automatic
//  run when the transcript is ready, a manual run and clear, and that a flag never mutes
//  or carries the matched word. Made-up words only; the list lives in a temporary file,
//  nothing is saved to the review folder and no audio plays.
//

import Foundation
import Testing
import AutoEditKit
@testable import CastSnip

@MainActor
struct FlaggedWordsEditorTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-flagged-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func words(_ text: String, from start: Double) -> [TranscriptWord] {
        text.split(separator: " ").enumerated().map { i, w in
            TranscriptWord(text: " " + w, start: start + Double(i) * 0.3, end: start + Double(i) * 0.3 + 0.25)
        }
    }

    /// Two 10 s tone tracks loaded in the editor, with a Flagged Words list on a temporary file.
    private func freshDefaults() -> UserDefaults {
        let name = "FlaggedWordsEditorTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private func loadedModel(_ dir: URL, terms: [FlaggedTerm], swears: Bool = false) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        let tone = (0..<Int(rate * 10)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let store = FlaggedWordsStore(url: dir.appendingPathComponent("FlaggedWords.json"), defaults: freshDefaults())
        store.terms = terms
        store.flagsSwearWords = swears
        let model = MultitrackEditorModel()
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        model.matchesTopicsAutomatically = false
        model.fetchesArticleTitlesOnAttach = false
        model.flaggedWordsStore = store
        model.importTracks([a, b], restore: false)
        try await waitReady(model)
        return model
    }

    private func waitReady(_ model: MultitrackEditorModel) async throws {
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let m) = model.status { Issue.record("failed: \(m)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
    }

    private func transcript() -> Transcript {
        Transcript(engine: "test", locale: "en-US",
                   tracks: [words("so I told Zorblax about it", from: 1), words("and then Zorblix's bike", from: 5)])
    }

    private func flags(_ model: MultitrackEditorModel) -> [ReviewEdit] {
        model.plan?.edits.filter { $0.kind == .flaggedWord } ?? []
    }

    @Test func storeSavesOnlyToItsFile() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("FlaggedWords.json")
        let defaults = freshDefaults()
        let store = FlaggedWordsStore(url: url, defaults: defaults)
        #expect(store.terms.isEmpty)
        #expect(!store.flagsSwearWords, "swear words are off by default")
        #expect(!store.hasAnything)
        store.flagsSwearWords = true
        #expect(FlaggedWordsStore(url: url, defaults: defaults).flagsSwearWords)
        #expect(store.hasAnything)
        store.add()
        store.terms[0].term = "Zorblax"
        store.terms[0].variantsText = "Sorblocks, Zee Bee"
        let reloaded = FlaggedWordsStore(url: url, defaults: freshDefaults())
        #expect(reloaded.terms.map(\.term) == ["Zorblax"])
        #expect(reloaded.terms[0].variants == ["Sorblocks", "Zee Bee"])
        reloaded.remove(reloaded.terms[0].id)
        #expect(FlaggedWordsStore(url: url, defaults: freshDefaults()).terms.isEmpty)
        #expect(FlaggedWordList.defaultURL.lastPathComponent == "FlaggedWords.json")
    }

    @Test func runsByItselfOnceWhenTheTranscriptIsReady() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, terms: [FlaggedTerm(term: "Zorblax")])
        #expect(flags(model).isEmpty)
        model.useTranscriptForTesting(transcript())
        let found = flags(model)
        #expect(found.count == 2)
        #expect(found.allSatisfy { !$0.isEnabled && $0.decision == nil && $0.proposal?.modelID == FlaggedWordDetector.modelID })
        #expect(Set(found.map(\.scope)) == [.track(0), .track(1)])
        #expect(found.map(\.note) == ["Flagged word", "Flagged word, close match"])
        #expect(found.allSatisfy { !$0.note.lowercased().contains("zorbl") })
        #expect(model.plan?.mutes.isEmpty ?? false, "a flag never mutes by itself")
        #expect(model.kindFilter.contains(.flaggedWord))
        // the UI can still say which word matched (recomputed, not stored)
        #expect(model.flaggedMatch(for: found[0])?.term == "Zorblax")
        #expect(model.flaggedMatch(for: found[1])?.exact == false)
        // once only: clearing then getting the transcript again doesn't bring them back
        model.clearFlaggedWords()
        #expect(flags(model).isEmpty)
        model.useTranscriptForTesting(transcript())
        #expect(flags(model).isEmpty)
    }

    @Test func emptyListDoesNothingAndManualRunWorks() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, terms: [])
        model.useTranscriptForTesting(transcript())
        #expect(flags(model).isEmpty)
        model.detectFlaggedWords()
        if case .failed(let m) = model.status { #expect(m.contains("Flagged Words")) } else { Issue.record("expected a hint") }

        model.flaggedWords.terms = [FlaggedTerm(term: "Zorblax")]
        model.detectFlaggedWords()
        try await waitReady(model)
        #expect(flags(model).count == 2)
        // a decision survives running again
        let first = flags(model)[0]
        model.judge(first.id, isFiller: false)
        model.detectFlaggedWords()
        try await waitReady(model)
        #expect(flags(model).count == 2)
        #expect(flags(model).first { $0.id == first.id }?.decision == .rejected)
    }

    @Test func automaticFlaggingKeepsDecisionsForARemovedTerm() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let removed = FlaggedTerm(term: "Zorblax"), retained = FlaggedTerm(term: "Quib")
        let model = try await loadedModel(dir, terms: [removed, retained])
        let t = Transcript(engine: "test", locale: "en-US", tracks: [
            words("Zorblax", from: 1) + words("Zorblax", from: 3) + words("Zorblax", from: 5) + words("Quib", from: 7), []
        ])
        let initial = try #require(model.plan)
        let seeded = initial.applyingFlaggedWords(transcript: t, terms: model.flaggedWords.activeTerms)
        model.editsChanged(seeded, actionName: "Find Flagged Words")
        let found = flags(model)
        try #require(found.count == 4)
        let acceptedID = found[0].id, rejectedID = found[1].id, undecidedID = found[2].id, retainedID = found[3].id
        model.judge(acceptedID, isFiller: true)
        model.judge(rejectedID, isFiller: false)
        model.judge(retainedID, isFiller: false)
        let before = try #require(model.plan)
        let accepted = try #require(before.edits.first { $0.id == acceptedID })
        let rejected = try #require(before.edits.first { $0.id == rejectedID })
        let stillMatches = try #require(before.edits.first { $0.id == retainedID })
        try #require(accepted.decision == .accepted && accepted.isEnabled && accepted.scope == .track(0))
        try #require(rejected.decision == .rejected && !rejected.isEnabled)
        try #require(found[2].decision == nil && stillMatches.decision == .rejected)
        try #require(before.mutes.contains { $0.kind == ReviewEdit.Kind.flaggedWord.rawValue })

        model.flaggedWords.remove(removed.id)
        try #require(model.flaggedWords.activeTerms.map { $0.term } == [retained.term])
        model.useTranscriptForTesting(t)
        let after = try #require(model.plan)
        #expect(flags(model) == [accepted, rejected, stillMatches])
        #expect(!after.edits.contains { $0.id == undecidedID })
        #expect(after.hasSamePlayback(as: before))

        model.detectFlaggedWords()
        try await waitReady(model)
        #expect(flags(model) == [stillMatches])
        #expect(model.plan?.mutes == initial.mutes)
    }

    @Test func findStatusesCountCoveredFlagsAsDetections() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, terms: [FlaggedTerm(term: "Zorblax")])
        model.contentPassStore = ContentPassStore(url: dir.appendingPathComponent("EditCues.json"), defaults: freshDefaults())
        var plan = try #require(model.plan)
        let restart = ReviewEdit(kind: .restart, scope: .muteBoth, startFrame: model.frame(4), endFrame: model.frame(6),
                                 fadeFrames: 10, isEnabled: true)
        plan.edits = [restart]
        model.editsChanged(plan, actionName: "test")
        model.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US", tracks: [[], words("Zorblax", from: 5)]))

        model.detectFlaggedWords()
        try await waitReady(model)
        #expect(model.lastAction == "1 flagged word found (0 to review)")
        #expect(model.summary.contains("1 flagged word (0 to review)"))

        model.detectAllFindPasses()
        try await waitReady(model)
        #expect(model.lastAction == "1 found")
        #expect(model.summary.contains("1 flagged word (0 to review)"))

        model.toggle(restart.id)
        model.detectFlaggedWords()
        try await waitReady(model)
        #expect(model.lastAction == "1 flagged word found")
        #expect(model.summary.contains("1 flagged word (1 to review)"))
    }

    @Test func aPassInASelectionIsNotFollowedByTheAutomaticRun() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, terms: [])
        let t = transcript()
        model.useTranscriptForTesting(t)
        let terms = [FlaggedTerm(term: "Zorblax")]
        model.flaggedWords.terms = terms
        let before = try #require(model.plan)
        try #require(before.edits.isEmpty)
        try #require(before.applyingFlaggedWords(transcript: t, terms: terms).edits.count == 2)

        model.rangeSelection = .init(track: nil, start: 8, end: 9)
        model.detectClicks()
        try await waitReady(model)
        #expect(flags(model).isEmpty)

        model.rangeSelection = nil
        model.detectClicks()
        try await waitReady(model)
        #expect(flags(model).count == 2)
    }

    @Test(arguments: [false, true])
    func flaggingASelectionLeavesTheRestForTheAutomaticRun(decided: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, terms: [])
        model.useTranscriptForTesting(transcript())
        let terms = [FlaggedTerm(term: "Zorblax")]
        model.flaggedWords.terms = terms
        let before = try #require(model.plan)
        try #require(flags(model).isEmpty)
        try #require(before.applyingFlaggedWords(transcript: transcript(), terms: terms).edits.count == 2)
        model.rangeSelection = .init(track: 0, start: 1.5, end: 2.5)
        model.detectFlaggedWords()
        try await waitReady(model)
        try #require(flags(model).count == 1)
        if decided { model.judge(flags(model)[0].id, isFiller: false) }
        let kept = try #require(flags(model).first)
        try #require(kept.decision == (decided ? .rejected : nil))

        model.rangeSelection = nil
        model.detectClicks()
        try await waitReady(model)
        #expect(flags(model).count == 2)
        #expect(flags(model).first { $0.id == kept.id } == kept)

        // The automatic run happens once.
        model.clearFlaggedWords()
        model.detectClicks()
        try await waitReady(model)
        #expect(flags(model).isEmpty)
    }

    @Test(arguments: [false, true])
    func automaticFlaggingKeepsAnUndecidedScopedFlagWhenAnAdjacentTermIsAdded(retyped: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, terms: [])
        let t = Transcript(engine: "test", locale: "en-US", tracks: [
            words("Zorblax Quib", from: 2), words("Zorblax", from: 7)
        ])
        model.useTranscriptForTesting(t)
        let zorblax = FlaggedTerm(term: "Zorblax"), quib = FlaggedTerm(term: "Quib")
        model.flaggedWords.terms = [zorblax]
        try #require(flags(model).isEmpty)
        model.rangeSelection = .init(track: 0, start: 1.5, end: 3)
        model.detectFlaggedWords()
        try await waitReady(model)
        try #require(flags(model).count == 1)
        let id = try #require(flags(model).first).id
        if retyped { model.setKind(id, .noise) }
        let before = try #require(model.plan)
        let kept = try #require(before.edits.first { $0.id == id })
        try #require(kept.decision == nil && kept.kind == (retyped ? .noise : .flaggedWord))

        model.flaggedWords.terms = [zorblax, quib]
        let merged = before.applyingFlaggedWords(transcript: t, terms: [zorblax, quib])
        try #require(merged.edits.count == 2)
        try #require(merged.edits[0].startFrame == kept.startFrame && merged.edits[0].endFrame > kept.endFrame)
        try #require(!merged.edits.contains { $0.id == id })
        let adjacent = try #require(before.applyingFlaggedWords(transcript: t, terms: [quib]).edits.first)

        model.rangeSelection = nil
        model.detectClicks()
        try await waitReady(model)
        let refreshed = try #require(model.plan).edits
        #expect(refreshed.count == 3)
        #expect(refreshed.first { $0.id == id } == kept)
        #expect(refreshed.contains { $0.kind == .flaggedWord && $0.proposal == adjacent.proposal })
        #expect(refreshed.contains { $0.kind == .flaggedWord && $0.scope == .track(1) })
    }

    @Test func transcriptArrivingAfterAScopedPassDefersAutomaticFlagging() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let terms = [FlaggedTerm(term: "Zorblax")]
        let model = try await loadedModel(dir, terms: terms)
        let before = try #require(model.plan)
        let t = transcript()
        try #require(model.transcript == nil && before.edits.isEmpty)
        try #require(before.applyingFlaggedWords(transcript: t, terms: terms).edits.count == 2)

        model.rangeSelection = .init(track: nil, start: 8, end: 9)
        model.detectClicks()
        try await waitReady(model)
        let message = model.lastAction
        // The background transcript's completion also calls autoFlagIfNeeded.
        model.useTranscriptForTesting(t)
        #expect(model.plan?.edits == before.edits)
        #expect(model.lastAction == message)

        model.rangeSelection = nil
        model.detectClicks()
        try await waitReady(model)
        #expect(flags(model).count == 2)
    }

    @Test func scopedFlagStatusesCountOnlyCurrentMatches() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, terms: [])
        model.contentPassStore = ContentPassStore(url: dir.appendingPathComponent("EditCues.json"), defaults: freshDefaults())
        let t = transcript()
        model.useTranscriptForTesting(t)
        model.flaggedWords.terms = [FlaggedTerm(term: "Zorblax")]
        model.rangeSelection = .init(track: 0, start: 1.5, end: 2.5)
        model.detectFlaggedWords()
        try await waitReady(model)
        let flag = try #require(flags(model).first)
        model.judge(flag.id, isFiller: false)
        model.detectFlaggedWords()
        try await waitReady(model)
        let rejected = try #require(flags(model).first)
        try #require(rejected.id == flag.id && rejected.decision == .rejected)
        #expect(model.lastAction == "1 flagged word found in selection (0 to review)")

        let absent = [FlaggedTerm(term: "quasarific")]
        model.flaggedWords.terms = absent
        let before = try #require(model.plan)
        try #require(before.applyingFlaggedWords(transcript: t, terms: absent).edits.isEmpty)
        model.detectFlaggedWords()
        try await waitReady(model)
        #expect(flags(model) == [rejected])
        #expect(model.lastAction == "No flagged words found in selection")

        model.detectAllFindPasses()
        try await waitReady(model)
        #expect(flags(model) == [rejected])
        #expect(model.lastAction == "Nothing found in selection")
    }

    @Test func flaggedWordsInASelectionKeepToItsTrackAndRange() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir, terms: [])
        let t = transcript()
        model.useTranscriptForTesting(t)
        let terms = [FlaggedTerm(term: "Zorblax")]
        model.flaggedWords.terms = terms
        let before = try #require(model.plan)
        let whole = before.applyingFlaggedWords(transcript: t, terms: terms)
        try #require(whole.edits.count == 2)
        try #require(whole.edits.contains { $0.scope == .track(1) })

        model.rangeSelection = .init(track: 0, start: 0, end: 10)
        model.detectFlaggedWords()
        try await waitReady(model)
        let found = flags(model)
        try #require(found.count == 1)
        #expect(found[0].scope == .track(0))
        #expect(model.lastAction == "1 flagged word found in selection")

        model.rangeSelection = .init(track: 0, start: 3, end: 9)
        model.detectFlaggedWords()
        try await waitReady(model)
        #expect(model.lastAction == "No flagged words found in selection")
        #expect(model.plan?.edits == found)
    }

    @Test func swearWordsOnlyWhenTurnedOn() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = Transcript(engine: "test", locale: "en-US", tracks: [words("oh shitting heck Zorblax", from: 1), words("a classy pass", from: 5)])
        let off = try await loadedModel(dir, terms: [FlaggedTerm(term: "Zorblax")])
        off.useTranscriptForTesting(t)
        #expect(flags(off).map(\.note) == ["Flagged word"])

        let dir2 = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir2) }
        let on = try await loadedModel(dir2, terms: [FlaggedTerm(term: "Zorblax")], swears: true)
        on.useTranscriptForTesting(t)
        let found = flags(on)
        #expect(found.map(\.note) == ["Flagged word (swear)", "Flagged word"])
        #expect(found.allSatisfy { !$0.isEnabled })
        #expect(on.flaggedMatch(for: found[0])?.swear == true)
        #expect(on.flaggedMatch(for: found[0])?.heard == "shitting")

        // swear words alone are enough to run
        let dir3 = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir3) }
        let only = try await loadedModel(dir3, terms: [], swears: true)
        only.useTranscriptForTesting(t)
        #expect(flags(only).count == 1)
    }
}
