//
//  EditListFollowTests.swift
//  CastSnipTests
//
//  The multitrack edit list's playback targets, reveal requests, and filters.
//

import Foundation
import Testing
@_spi(Testing) import AutoEditKit
@testable import CastSnip

@MainActor
struct EditListFollowTests {
    private func edit(_ start: Int64, _ end: Int64) -> ReviewEdit {
        ReviewEdit(kind: .filler, scope: .track(0), startFrame: start, endFrame: end, fadeFrames: 0, isEnabled: true)
    }

    private func follow(_ edits: [ReviewEdit], at frame: Int64,
                        audition: MultitrackEditorModel.PlaybackAudition? = nil) -> UUID? {
        MultitrackEditorModel.editToFollow(in: edits, at: frame, audition: audition)
    }

    @Test func pausedRevealStaysOnTheSelectedOverlap() {
        let earlier = edit(100, 500), later = edit(200, 400)
        let list = [earlier, later]
        #expect(follow(list, at: 300) == earlier.id)
        #expect(MultitrackEditorModel.pausedEditToReveal(in: list, at: 300, selected: later.id) == later.id)
        #expect(MultitrackEditorModel.pausedEditToReveal(in: list, at: 300, selected: earlier.id) == earlier.id)
        #expect(MultitrackEditorModel.pausedEditToReveal(in: list, at: 450, selected: later.id) == earlier.id)
        #expect(MultitrackEditorModel.pausedEditToReveal(in: list, at: 300, selected: nil) == earlier.id)
    }

    @Test func followsTheEditAtOrNearestThePlayhead() {
        let a = edit(100, 200), b = edit(400, 500), c = edit(450, 900)
        let list = [a, b, c]
        #expect(follow(list, at: 150) == a.id)   // inside a
        #expect(follow(list, at: 460) == b.id)   // inside b and c, with b starting earlier
        #expect(follow(list, at: 250) == a.id)   // 50 after a, 150 before b
        #expect(follow(list, at: 350) == b.id)   // 150 after a, 50 before b
        #expect(follow(list, at: 300) == a.id)   // halfway, with a starting earlier
        #expect(follow(list, at: 0) == a.id)     // before every edit
        #expect(follow(list, at: 5000) == c.id)  // after every edit
        #expect(follow([], at: 10) == nil)
    }

    @Test func flashesOnlyWhileThePlayheadIsInsideTheFollowedEdit() {
        let a = edit(100, 200), b = edit(400, 500)
        let list = [a, b]
        #expect(MultitrackEditorModel.editUnderPlayhead(in: list, at: 150, following: a.id) == a.id)
        #expect(MultitrackEditorModel.editUnderPlayhead(in: list, at: 200, following: a.id) == nil)
        #expect(MultitrackEditorModel.editUnderPlayhead(in: list, at: 150, following: b.id) == nil)
        #expect(MultitrackEditorModel.editUnderPlayhead(in: list, at: 450, following: b.id) == b.id)
        #expect(MultitrackEditorModel.editUnderPlayhead(in: list, at: 450, following: nil) == nil)
        #expect(MultitrackEditorModel.editUnderPlayhead(in: [], at: 10, following: a.id) == nil)
    }

    @Test func kindChipClickTogglesAndOptionClickSolos() {
        let all = Set(ReviewEdit.Kind.allCases)
        func click(_ filter: Set<ReviewEdit.Kind>, _ kind: ReviewEdit.Kind, solo: Bool) -> Set<ReviewEdit.Kind> {
            MultitrackEditorModel.kindFilter(filter, clicking: kind, solo: solo)
        }
        // A plain click toggles only that kind.
        #expect(click(all, .falseStart, solo: false) == all.subtracting([.falseStart]))
        #expect(click(all.subtracting([.falseStart]), .falseStart, solo: false) == all)
        #expect(click([.falseStart], .falseStart, solo: false).isEmpty)
        // Option-click shows only that kind, whether it was on or off.
        #expect(click(all, .falseStart, solo: true) == [.falseStart])
        #expect(click([.filler, .pop], .falseStart, solo: true) == [.falseStart])
        #expect(click([.filler, .falseStart], .falseStart, solo: true) == [.falseStart])
        #expect(click([.filler], .falseStart, solo: true) == [.falseStart])
        // Option-clicking the only kind shown brings every kind back.
        #expect(click([.falseStart], .falseStart, solo: true) == all)
    }

    @Test func soloAndShowAllLeaveChaptersAlone() {
        let model = MultitrackEditorModel()
        let all = Set(ReviewEdit.Kind.allCases)
        #expect(model.showsAllKinds)

        model.clickKindChip(.repeatPhrase, solo: true)
        #expect(model.kindFilter == [.repeatPhrase])
        #expect(!model.showsAllKinds)
        #expect(model.showChapters)
        model.clickKindChip(.repeatPhrase, solo: true)
        #expect(model.kindFilter == all)

        model.showOnlyKind(.flaggedWord)
        #expect(model.kindFilter == [.flaggedWord])
        model.showOnlyKind(.flaggedWord)
        #expect(model.kindFilter == [.flaggedWord])
        model.showAllKinds()
        #expect(model.kindFilter == all)
        #expect(model.showsAllKinds)

        model.clickKindChip(.pop, solo: false)
        #expect(model.kindFilter == all.subtracting([.pop]))

        // Hidden chapters stay hidden through solo and All.
        model.showChapters = false
        model.clickKindChip(.filler, solo: true)
        model.showAllKinds()
        #expect(model.showChapters == false)
    }

    @Test func prefersAnExplicitlyAuditionedEditWithinItsPlaybackRange() {
        let a = edit(600, 650), b = edit(1000, 1100)
        #expect(follow([a, b], at: 640) == a.id)
        // Prefer b while auditioning its lead-in, even when the playhead is inside a.
        #expect(follow([a, b], at: 640, audition: .edit(b.id, sourceFrames: 500...1600)) == b.id)
        // Beyond b's context, follow the edit at the playhead.
        #expect(follow([a, b], at: 640, audition: .edit(b.id, sourceFrames: 900...1200)) == a.id)
        // Ignore an auditioned edit that is hidden from the list.
        #expect(follow([a], at: 640, audition: .edit(b.id, sourceFrames: 500...1600)) == a.id)
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("edit-follow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Load two tone tracks (20 seconds unless asked) with review saving and playback disabled.
    private func loadedModel(_ dir: URL, listDefaults: UserDefaults? = nil, seconds: Double = 20) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        let tone = (0..<Int(rate * seconds)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let model = MultitrackEditorModel(listDefaults: listDefaults)
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        model.importTracks([a, b], restore: false)
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let message) = model.status {
                Issue.record("import failed: \(message)")
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
        return model
    }

    private func listed(_ model: MultitrackEditorModel, at start: Double, enabled: Bool = true,
                        decision: ReviewEdit.Decision? = nil) -> ReviewEdit {
        var edit = ReviewEdit(kind: .filler, scope: .track(0), startFrame: model.frame(start),
                              endFrame: model.frame(start + 0.5), fadeFrames: 0, isEnabled: enabled)
        edit.decision = decision
        return edit
    }

    @Test(.timeLimit(.minutes(1))) func playheadEditFollowsListedEditsAndClearsOnStop() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)

        model.rangeSelection = .init(track: 0, start: 2, end: 3)
        let beforeAdding = model.editRevealRevision
        model.addManual(cut: false, kind: .filler)
        let filler = try #require(model.selectedEditID)
        #expect(model.visibleEdits.contains { $0.id == filler })
        #expect(model.editRevealRevision != beforeAdding)
        model.rangeSelection = .init(track: nil, start: 4, end: 5)
        model.addManual(cut: true)
        let cut = try #require(model.selectedEditID)
        #expect(model.visibleEdits.contains { $0.id == cut })

        defer { model.stop() }
        model.playhead = 2.5
        model.updatePlayheadEdit()
        #expect(model.playbackRevealID == nil)

        // Ordinary playback can follow another row inside the selected edit's lead-in.
        model.playbackDidStart(audition: nil)
        model.updatePlayheadEdit()
        #expect(model.playheadEditID == filler)
        #expect(model.passingEditID == filler)
        #expect(model.playbackRevealID == filler)
        #expect(model.selectedEditID == cut)

        // A click while playing moves the followed row. The list must jump
        // there; easing across the rows in between collapses the editor.
        model.seek(to: 4.5)
        #expect(model.isPlaying)
        #expect(model.playheadEditID == cut)
        #expect(model.timelineSeekJumpsList)
        model.seek(to: 4.6)
        #expect(model.playheadEditID == cut)
        #expect(!model.timelineSeekJumpsList)
        model.seek(to: 2.5)
        #expect(model.playheadEditID == filler)
        #expect(model.consumeTimelineSeekJump())
        #expect(!model.timelineSeekJumpsList)

        model.playbackDidStart(audition: .edit(cut, sourceFrames: model.frame(1)...model.frame(8)))
        model.updatePlayheadEdit()
        #expect(model.playbackRevealID == cut)
        // The playhead is still in the lead-in, before the cut's timestamp.
        #expect(model.passingEditID == nil)
        model.playbackDidStart(audition: nil)
        model.updatePlayheadEdit()
        #expect(model.playbackRevealID == filler)
        #expect(model.passingEditID == filler)

        model.kindFilter.remove(.filler)
        model.updatePlayheadEdit()
        #expect(model.playheadEditID == cut)
        #expect(model.passingEditID == nil)
        model.stop()
        #expect(model.playheadEditID == nil)
        #expect(model.passingEditID == nil)
        #expect(model.playbackRevealID == nil)

        // A click that places the playhead while paused scrolls to that time,
        // and does not flash the row (nothing is passing).
        model.kindFilter.insert(.filler)
        let beforeSeek = model.pausedPlayheadRevision
        model.seek(to: 4.5)
        #expect(model.isPlaying == false)
        #expect(model.playheadEditID == cut)
        #expect(model.passingEditID == nil)
        #expect(model.playbackRevealID == nil)
        #expect(model.pausedPlayheadRevision != beforeSeek)
        let sameEdit = model.pausedPlayheadRevision
        model.seek(to: 4.2)
        #expect(model.playheadEditID == cut)
        #expect(model.pausedPlayheadRevision != sameEdit)
        model.seek(to: 2.5)
        #expect(model.playheadEditID == filler)

        // Placing the playhead inside the selected edit still scrolls there,
        // and a later click moves on to the edit at the new time.
        model.select(filler, audition: false)
        let held = model.pausedPlayheadRevision
        model.seek(to: 2.2)
        #expect(model.playheadEditID == filler)
        #expect(model.pausedPlayheadRevision != held)
        #expect(model.selectedEditID == filler)
        model.seek(to: 4.5)
        #expect(model.playheadEditID == cut)

        let beforeReselecting = model.editRevealRevision
        model.select(cut, audition: false)
        #expect(model.selectedEditID == cut)
        #expect(model.editRevealRevision != beforeReselecting)
        let beforeStepping = model.editRevealRevision
        model.step(1)
        #expect(model.selectedEditID == cut)
        #expect(model.editRevealRevision != beforeStepping)

        // A paused click inside an overlap keeps the edit that click selected.
        // The nearer-start follower would scroll to the earlier filler instead.
        model.rangeSelection = .init(track: 0, start: 2.2, end: 2.8)
        model.addManual(cut: true)
        let overlap = try #require(model.selectedEditID)
        #expect(overlap != filler)
        model.seek(to: 2.5)
        #expect(model.selectedEditID == overlap)
        #expect(model.playheadEditID == overlap)

        // Selecting or stepping replaces that paused target. A recreated list
        // scrolls to playheadEditID, so it has to be the row just chosen.
        model.seek(to: 4.5)
        #expect(model.playheadEditID == cut)
        model.select(filler, audition: false)
        #expect(model.selectedEditID == filler)
        #expect(model.playheadEditID == filler)
        let stepped = model.neighbour(of: filler, offset: 1)
        // A private suite, so turning autoplay off does not write the shared preference.
        let suite = "edit-follow-step-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        model.settings = AutoEditSettingsStore(defaults: defaults)
        model.settings.autoPlayOnJump = false
        model.step(1)
        #expect(model.selectedEditID == stepped)
        #expect(stepped != filler)
        #expect(model.playheadEditID == stepped)
    }

    @Test(.timeLimit(.minutes(1))) func chapterAuditionKeepsTheChapterAsThePlaybackTarget() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        defer { model.stop() }

        model.rangeSelection = .init(track: 0, start: 2, end: 3)
        model.addManual(cut: false)
        let editID = try #require(model.selectedEditID)
        model.playhead = 2.5
        model.addChapterAtPlayhead()
        let chapterID = try #require(model.selectedChapterID)

        model.playbackDidStart(audition: .chapter(chapterID))
        model.updatePlayheadEdit()
        #expect(model.playbackRevealID == chapterID)
        #expect(model.playheadEditID == nil)
        #expect(model.passingEditID == nil)

        model.playbackDidStart(audition: nil)
        model.updatePlayheadEdit()
        #expect(model.playbackRevealID == editID)
        #expect(model.passingEditID == editID)
        #expect(model.selectedChapterID == chapterID)
    }

    @Test(.timeLimit(.minutes(1))) func invalidAuditionContextIsSafeDuringOrdinaryPlayback() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        let suite = "edit-follow-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        model.settings = AutoEditSettingsStore(defaults: defaults)
        defer { model.stop() }

        model.playbackDidStart(audition: nil)
        model.settings.auditionSeconds = .greatestFiniteMagnitude
        model.updatePlayheadEdit()
        #expect(model.playbackRevealID == nil)
        #expect(model.auditionContext == model.duration)

        for invalid in [-1.0, .infinity, .nan] {
            model.settings.auditionSeconds = invalid
            #expect(model.auditionContext == 0)
        }
    }

    /// A loaded model with one second of audition context, auto-play off, and two mutes: a short
    /// one at 2–3 s on track 0 and a long one at 6–16 s on track 1.
    private func modelWithShortAndLongEdit(_ dir: URL, defaults: UserDefaults) async throws
        -> (model: MultitrackEditorModel, short: UUID, long: UUID) {
        let model = try await loadedModel(dir)
        model.settings = AutoEditSettingsStore(defaults: defaults)
        model.settings.auditionSeconds = 1
        model.settings.autoPlayOnJump = false
        model.rangeSelection = .init(track: 0, start: 2, end: 3)
        model.addManual(cut: false)
        let short = try #require(model.selectedEditID)
        model.rangeSelection = .init(track: 1, start: 6, end: 16)
        model.addManual(cut: false)
        let long = try #require(model.selectedEditID)
        #expect(model.visibleEdits.map { $0.id } == [short, long])
        return (model, short, long)
    }

    private func view(_ model: MultitrackEditorModel, is start: Double, _ duration: Double) -> Bool {
        abs(model.viewStart - start) < 1e-6 && abs(model.viewDuration - duration) < 1e-6
    }

    /// A 40-second model with default audition settings (3 s of context, auto-play on), a mute
    /// at 2–2.5 s on track 0 and one starting at 8 s on track 1, a 10-second zoom, and a playback
    /// request observer. With the default end at 14.8 s, the second edit's lead-in and handles span
    /// 98% of the window, past the 95% paging point.
    private func modelForListAudition(_ dir: URL, defaults: UserDefaults, editEnd: Double = 14.8) async throws
        -> (model: MultitrackEditorModel, player: EditPlayer, short: UUID, edit: ReviewEdit) {
        let model = try await loadedModel(dir, seconds: 40)
        model.settings = AutoEditSettingsStore(defaults: defaults)
        try #require(model.auditionContext == 3)
        try #require(model.settings.autoPlayOnJump)
        model.rangeSelection = .init(track: 0, start: 2, end: 2.5)
        model.addManual(cut: false)
        let short = try #require(model.selectedEditID)
        model.rangeSelection = .init(track: 1, start: 8, end: editEnd)
        model.addManual(cut: false)
        let edit = try #require(model.selectedEdit)
        let player = try #require(model.player)
        player.setPlaybackRequestObserver { _ in }
        model.playsAudio = true
        model.viewDuration = 10
        return (model, player, short, edit)
    }

    /// Select `edit` from the list, or step to it from the short edit with the keyboard.
    private func choose(_ edit: ReviewEdit, after short: UUID, in model: MultitrackEditorModel, byKeyboard: Bool) {
        if byKeyboard {
            model.selectedEditID = short
            model.step(1)
        } else {
            model.select(edit.id, audition: true)
        }
    }

    /// Move the stand-in player to `t` and wait for a playback tick to publish it.
    private func playerReaches(_ t: Double, _ model: MultitrackEditorModel, _ player: EditPlayer) async throws {
        player.seek(to: model.frame(t))
        for _ in 0..<100 where model.playhead != t {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(model.playhead == t)
    }

    /// Both handles of `e` and the playhead are inside the window.
    private func showsHandlesAndPlayhead(_ model: MultitrackEditorModel, _ e: ReviewEdit) -> Bool {
        let end = model.viewStart + model.viewDuration
        return model.viewStart <= model.seconds(e.startFrame) && model.seconds(e.endFrame) <= end
            && model.viewStart <= model.playhead && model.playhead <= end
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func listOrKeyboardAuditionKeepsTheLeadInAndHandlesInView(byKeyboard: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-viewport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (model, player, short, edit) = try await modelForListAudition(dir, defaults: defaults)
        defer { model.stop() }

        // The offscreen selection scrolls once, to the audition start.
        model.viewStart = 25
        choose(edit, after: short, in: model, byKeyboard: byKeyboard)
        try #require(model.selectedEditID == edit.id)
        try #require(model.isPlaying)
        #expect(view(model, is: 5, 10))
        #expect(abs(model.playhead - 5) < 1e-6)

        // Up to the end handle the view stays, including past 95% of the window.
        for t in [9.0, 14.6] {
            try await playerReaches(t, model, player)
            #expect(view(model, is: 5, 10))
            #expect(showsHandlesAndPlayhead(model, edit))
        }
        // Past the end handle the trailing context pages as ordinary playback does.
        try await playerReaches(16, model, player)
        #expect(view(model, is: 15, 10))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func listOrKeyboardAuditionOfAVisibleEditNeitherScrollsNorPages(byKeyboard: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-viewport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (model, player, short, edit) = try await modelForListAudition(dir, defaults: defaults)
        defer { model.stop() }

        // The audition start (5 s) through the end handle (14.8 s) is already in view.
        model.viewStart = 4.9
        choose(edit, after: short, in: model, byKeyboard: byKeyboard)
        try #require(model.isPlaying)
        #expect(view(model, is: 4.9, 10))
        try await playerReaches(14.6, model, player)   // past 95% of the window, before the end handle
        #expect(view(model, is: 4.9, 10))
        #expect(showsHandlesAndPlayhead(model, edit))

        // A seek past the paging point and before the end handle ends the hold.
        model.seek(to: 14.5)
        for _ in 0..<100 where view(model, is: 4.9, 10) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(view(model, is: 13.5, 10))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func listOrKeyboardAuditionLeavesTrailingContextClipped(byKeyboard: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-viewport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (model, _, short, edit) = try await modelForListAudition(dir, defaults: defaults, editEnd: 10)
        defer { model.stop() }

        // The 5–10 s lead-in and handles are visible, while the audition continues to 13 s.
        model.viewStart = 2
        choose(edit, after: short, in: model, byKeyboard: byKeyboard)
        try #require(model.selectedEditID == edit.id)
        try #require(model.isPlaying)
        #expect(view(model, is: 2, 10))
        #expect(model.playhead == 5)
        #expect(showsHandlesAndPlayhead(model, edit))
    }

    @Test(.timeLimit(.minutes(1))) func zoomingInDuringAListAuditionResumesPaging() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-viewport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (model, player, _, edit) = try await modelForListAudition(dir, defaults: defaults)
        defer { model.stop() }

        model.viewStart = 5
        model.select(edit.id, audition: true)
        try #require(model.isPlaying)
        try #require(view(model, is: 5, 10))

        // Zoom in during the lead-in so the end handle falls outside the window.
        model.zoom(by: 2, around: 5)
        try #require(view(model, is: 5, 5))
        try await playerReaches(11, model, player)
        #expect(view(model, is: 10.5, 5))
    }

    @Test(.timeLimit(.minutes(1))) func listAuditionOfAnEditEndingBeforeItsLeadInSetsNoHold() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-viewport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (model, _, _, _) = try await modelForListAudition(dir, defaults: defaults)
        defer { model.stop() }

        // With 3 s of context, this restored edit's lead-in is at 21 s and its end is at 20 s.
        let reversed = ReviewEdit(kind: .filler, scope: .track(0), startFrame: model.frame(24),
                                  endFrame: model.frame(20), fadeFrames: 0, isEnabled: false)
        var plan = try #require(model.plan)
        plan.edits.append(reversed)
        model.editsChanged(plan, actionName: "Restore Edit")

        model.viewStart = 13
        model.select(reversed.id, audition: true)
        try #require(model.selectedEditID == reversed.id)
        try #require(model.isPlaying)
        #expect(view(model, is: 13, 10))
        #expect(model.playhead == 21)

        // A 20–21 s hold would keep this window, whose paging point (20.7 s) is before the playhead.
        model.viewStart = 11.2
        for _ in 0..<100 where view(model, is: 11.2, 10) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(view(model, is: 20, 10))
    }

    @Test(.timeLimit(.minutes(1))) func listAuditionHoldEndsWhenThePlayheadMovesBeforeTheLeadIn() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-viewport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (model, player, _, edit) = try await modelForListAudition(dir, defaults: defaults)
        defer { model.stop() }

        model.viewStart = 5
        model.select(edit.id, audition: true)
        try #require(model.isPlaying)
        try #require(view(model, is: 5, 10))
        try await playerReaches(14.6, model, player)
        #expect(view(model, is: 5, 10))

        // Moving the player directly stands in for a remap that leaves the playhead before the lead-in.
        try await playerReaches(3, model, player)
        #expect(view(model, is: 2, 10))
        try await playerReaches(11.6, model, player)
        #expect(view(model, is: 10.6, 10))
    }

    @Test(.timeLimit(.minutes(1))) func listAuditionHoldSurvivesAFirstTickLessThanAFrameBeforeTheLeadIn() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-viewport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (model, player, short, edit) = try await modelForListAudition(dir, defaults: defaults)
        defer { model.stop() }

        // The lead-in and the window start at 5.00005 s. Playback starts on the frame at 5 s, 0.4 frame earlier.
        model.settings.auditionSeconds = 2.99995
        model.viewStart = 25
        choose(edit, after: short, in: model, byKeyboard: false)
        try #require(model.isPlaying)
        #expect(view(model, is: 5.00005, 10))
        try await playerReaches(5, model, player)
        #expect(view(model, is: 5.00005, 10))
        try await playerReaches(14.6, model, player)   // past 95% of the window, before the end handle
        #expect(view(model, is: 5.00005, 10))
        #expect(showsHandlesAndPlayhead(model, edit))

        // Three frames before the 5 s frame is more than a frame before the lead-in and ends the hold.
        try await playerReaches(4.999625, model, player)
        #expect(view(model, is: 3.999625, 10))
    }

    @Test(.timeLimit(.minutes(1))) func selectingAnEditKeepsTheZoom() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-viewport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (model, short, long) = try await modelWithShortAndLongEdit(dir, defaults: defaults)
        defer { model.stop() }

        // Zoomed in on the long edit's end edge, a timeline click keeps the view in place.
        model.selectedEditID = short
        model.viewStart = 15
        model.viewDuration = 2
        model.select(long, audition: false, keepsView: true)
        #expect(model.selectedEditID == long)
        #expect(view(model, is: 15, 2))
        #expect(abs(model.playhead - 5) < 1e-6)

        // From the list, the same zoom scrolls to the long edit's start, less the context.
        model.selectedEditID = short
        model.viewStart = 15
        model.viewDuration = 2
        model.select(long, audition: false)
        #expect(view(model, is: 5, 2))

        // ↑ / ↓ keep the zoom too. The short edit with its context is wider than this view.
        model.viewStart = 15
        model.step(-1)
        #expect(model.selectedEditID == short)
        #expect(view(model, is: 1, 2))
        model.step(1)
        #expect(model.selectedEditID == long)
        #expect(view(model, is: 5, 2))

        // Reselecting the row brings its lead-in into view alongside the visible start handle.
        model.viewStart = 5.5
        model.clickEditRow(long, pressedAt: Date())
        #expect(view(model, is: 5, 2))

        // Center the offscreen short edit at the current zoom, clamped to the start of the file.
        model.viewStart = 7
        model.viewDuration = 13
        model.select(short, audition: false)
        #expect(view(model, is: 0, 13))
        // Already in view.
        model.select(short, audition: false)
        #expect(view(model, is: 0, 13))
    }

    @Test(.timeLimit(.minutes(1))) func timelineAuditionKeepsTheViewportDuringPlayback() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-viewport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (model, _, long) = try await modelWithShortAndLongEdit(dir, defaults: defaults)
        defer { model.stop() }
        let player = try #require(model.player)
        player.setPlaybackRequestObserver { _ in }
        model.playsAudio = true
        model.settings.autoPlayOnJump = true
        model.viewStart = 15
        model.viewDuration = 2

        model.select(long, audition: true, keepsView: true)
        try #require(model.isPlaying)
        #expect(player.position == model.frame(5))
        player.seek(to: model.frame(5.5))
        // Wait for a playback tick to publish the player's new position.
        for _ in 0..<100 where model.playhead != 5.5 {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(model.playhead == 5.5)
        #expect(view(model, is: 15, 2))

        model.play(from: 7)
        for _ in 0..<100 where model.playhead != 7 {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(model.playhead == 7)
        #expect(view(model, is: 6.8, 2))
    }

    @Test(.timeLimit(.minutes(1))) func clickDuringATimelineAuditionResumesPaging() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-viewport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (model, _, long) = try await modelWithShortAndLongEdit(dir, defaults: defaults)
        defer { model.stop() }
        let player = try #require(model.player)
        player.setPlaybackRequestObserver { _ in }
        model.playsAudio = true
        model.settings.autoPlayOnJump = true
        model.viewStart = 15
        model.viewDuration = 2

        // A double-click on the long edit auditions it without moving the view.
        model.select(long, audition: true, keepsView: true)
        try #require(model.isPlaying)
        #expect(view(model, is: 15, 2))

        // A ruler click in the last 5% of the window resumes paging on the next tick.
        model.seek(to: 16.95)
        #expect(model.isPlaying)
        for _ in 0..<100 where view(model, is: 15, 2) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(view(model, is: 16.75, 2))
    }

    @Test(.timeLimit(.minutes(1))) func selectionShowsSourceAuditionContextAcrossInsertedRoom() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-viewport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = try await loadedModel(dir)
        model.settings = AutoEditSettingsStore(defaults: defaults)
        model.settings.auditionSeconds = 1
        let wasShowingTightened = model.showTightened
        model.showTightened = false
        defer { model.showTightened = wasShowingTightened }

        model.playhead = 9.5
        model.rangeSelection = .init(track: nil, start: 0, end: 2)
        model.insertGap()
        try #require(model.collapsed)
        model.rangeSelection = .init(track: 0, start: 10, end: 11)
        model.addManual(cut: false)
        let id = try #require(model.selectedEditID)
        model.viewStart = 0
        model.viewDuration = 6

        model.select(id, audition: false)
        #expect(view(model, is: 8.5, 6))
        #expect(model.displayPlayhead == 9)
    }

    @Test(.timeLimit(.minutes(1))) func findFalseStartsShowsTheInitialResultWithoutAuditioning() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-viewport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = try await loadedModel(dir)
        model.settings = AutoEditSettingsStore(defaults: defaults)
        model.settings.auditionSeconds = 1
        model.settings.autoPlayOnJump = true
        model.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US", tracks: [
            [TranscriptWord(text: " We", start: 10.5, end: 10.7),
             TranscriptWord(text: " were,", start: 10.75, end: 11),
             TranscriptWord(text: " we", start: 11.5, end: 11.7),
             TranscriptWord(text: " decided", start: 11.75, end: 12.3)],
            []
        ]))
        model.viewStart = 0
        model.viewDuration = 5
        model.playhead = 2
        try #require(model.selectedEditID == nil)

        model.detectRestarts(.falseStart)
        for _ in 0..<200 where model.isBusy {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(model.status == .ready)
        let edit = try #require(model.selectedEdit)
        let start = model.seconds(edit.startFrame)
        let end = model.seconds(edit.endFrame)
        #expect(edit.kind == .falseStart)
        #expect(model.viewStart > 5)
        #expect(model.viewDuration == 5)
        #expect(model.viewStart <= start - 1)
        #expect(model.viewStart + model.viewDuration >= end + 1)
        #expect(model.playhead == 2)
        #expect(!model.isPlaying)
        #expect(!edit.auditioned)
    }

    @Test(.timeLimit(.minutes(1))) func findPassWithNoResultsLeavesTheViewportAlone() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-viewport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = try await loadedModel(dir, seconds: 90)
        model.settings = AutoEditSettingsStore(defaults: defaults)
        model.settings.auditionSeconds = 1
        model.settings.autoPlayOnJump = false

        // Leave the manual mute at 2 s in the list and clear its selection.
        model.rangeSelection = .init(track: 0, start: 2, end: 3)
        model.addManual(cut: false)
        let manual = try #require(model.selectedEditID)
        model.selectedEditID = nil
        model.viewStart = 60
        model.viewDuration = 10

        // Speech with no restart in it.
        model.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US", tracks: [
            [TranscriptWord(text: " Thanks", start: 30, end: 30.4),
             TranscriptWord(text: " for", start: 30.45, end: 30.6),
             TranscriptWord(text: " listening.", start: 30.65, end: 31.2)],
            []
        ]))
        model.detectRestarts(.falseStart)
        for _ in 0..<200 where model.isBusy {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(model.status == .ready)
        try #require(model.plan?.edits.contains { $0.kind == .falseStart } == false)
        #expect(model.visibleEdits.map { $0.id } == [manual])
        #expect(model.selectedEditID == nil)
        #expect(view(model, is: 60, 10))
    }

    @Test(.timeLimit(.minutes(1))) func zoomToEditStillFitsTheWholeEdit() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-viewport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (model, _, long) = try await modelWithShortAndLongEdit(dir, defaults: defaults)
        defer { model.stop() }

        model.viewStart = 15
        model.viewDuration = 2
        model.select(long, audition: false)
        let e = try #require(model.selectedEdit)
        model.reveal(e)   // Z
        #expect(model.viewDuration >= 12)
        #expect(model.viewStart <= 5)
        #expect(model.viewStart + model.viewDuration >= 17)
    }

    @Test(.timeLimit(.minutes(1))) func visibleEditsRefreshAfterPlanAndFilterChanges() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        let detection = ReviewEdit(FillerProposal(track: 0, score: 0.9, detectedStartSec: 2, detectedEndSec: 3,
                                                  coreStartSec: 2, coreEndSec: 3, startSec: 2, endSec: 3,
                                                  startFrame: model.frame(2), endFrame: model.frame(3), fadeFrames: 0,
                                                  sampleRate: model.rate, context: "isolated", role: "speaker",
                                                  otherSpeechFraction: 0, flags: [], tier: .review, isEnabled: false))
        plan.edits = [detection]
        plan.silenceMutes = [Mute(track: 0, startFrame: detection.startFrame, endFrame: detection.endFrame,
                                  fadeFrames: 0, kind: "silence")]
        #expect(model.visibleEdits.isEmpty)
        model.editsChanged(plan, actionName: "Add Detection")
        #expect(model.alreadySilentCount == 1)
        #expect(model.visibleEdits.isEmpty)
        model.showAlreadySilent = true
        #expect(model.visibleEdits.map(\.id) == [detection.id])
        model.showDisabled = false
        #expect(model.visibleEdits.isEmpty)
        model.showDisabled = true
        model.showAlreadySilent = false
        #expect(model.visibleEdits.isEmpty)
        model.clearSilence()
        #expect(model.alreadySilentCount == 0)
        #expect(model.visibleEdits.map(\.id) == [detection.id])

        model.clickKindChip(.pop, solo: true)
        #expect(model.visibleEdits.isEmpty)
        model.clickKindChip(.pop, solo: true)
        #expect(model.visibleEdits.map { $0.id } == [detection.id])
    }

    @Test(.timeLimit(.minutes(1))) func listedEditsStayInTimeOrderWhenSomeNeedAListen() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        func trim(_ start: Double, _ end: Double, _ warnings: [JoinCheck.Warning] = []) -> ReviewEdit {
            ReviewEdit(content: ContentProposal(kind: .contentTrim, track: 0, start: start, end: end, score: 0.8,
                                                reason: "section", flags: warnings.map { "join:" + $0.rawValue }),
                       rate: model.rate)
        }
        let early = trim(1, 2)
        let warnedMid = trim(4, 5, [.gapStays])
        let filler = edit(model.frame(6), model.frame(6.5))
        let late = trim(8, 9)
        let warnedLate = trim(12, 13, [.clipsWord, .levelJump])
        var plan = try #require(model.plan)
        plan.edits = [warnedLate, late, filler, warnedMid, early]   // deliberately out of order
        model.editsChanged(plan, actionName: "Add Edits")

        // Warned and unwarned edits interleave by start time.
        #expect(model.visibleEdits.map { $0.id } == [early.id, warnedMid.id, filler.id, late.id, warnedLate.id])

        // The same with a single kind selected.
        model.kindFilter = [.contentTrim]
        #expect(model.visibleEdits.map { $0.id } == [early.id, warnedMid.id, late.id, warnedLate.id])

        // Warned rows carry every warning in full for their marker.
        let listed = model.visibleEdits
        let mid = try #require(listed.first { $0.id == warnedMid.id })
        let last = try #require(listed.first { $0.id == warnedLate.id })
        #expect(MultitrackEditorModel.joinWarningHelp(mid) == "Needs a listen: " + JoinCheck.Warning.gapStays.text)
        #expect(MultitrackEditorModel.joinWarningHelp(last)
                == "Needs a listen: " + [JoinCheck.Warning.clipsWord.text, JoinCheck.Warning.levelJump.text].joined(separator: "; "))
        #expect(listed.filter { $0.joinWarnings.isEmpty }.allSatisfy { MultitrackEditorModel.joinWarningHelp($0) == nil })
    }

    @Test(.timeLimit(.minutes(1))) func hideReviewedListsOnlyUndecidedEditsAndKeepsTheSelectedOne() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        let a = listed(model, at: 1)
        let b = listed(model, at: 3, decision: .accepted)
        let c = listed(model, at: 5, enabled: false)
        let d = listed(model, at: 7, enabled: false, decision: .rejected)
        let e = listed(model, at: 9, decision: .adjusted)
        plan.edits = [a, b, c, d, e]
        model.editsChanged(plan, actionName: "Add Edits")
        model.selectedEditID = nil

        #expect(!model.hideReviewed)
        #expect(model.visibleEdits.map { $0.id } == [a.id, b.id, c.id, d.id, e.id])
        #expect(model.listReviewProgress.reviewed == 3)
        #expect(model.listReviewProgress.left == 2)

        model.hideReviewed = true
        #expect(model.visibleEdits.map { $0.id } == [a.id, c.id])
        model.showDisabled = false
        #expect(model.visibleEdits.map { $0.id } == [a.id])
        #expect(model.listReviewProgress.reviewed == 3)
        #expect(model.listReviewProgress.left == 1)
        model.showDisabled = true

        model.select(b.id, audition: false)
        #expect(model.visibleEdits.map { $0.id } == [a.id, b.id, c.id])
        #expect(model.listReviewProgress.left == 2)
        model.select(a.id, audition: false)
        #expect(model.visibleEdits.map { $0.id } == [a.id, c.id])

        model.select(d.id, audition: false)
        #expect(model.visibleEdits.map { $0.id } == [a.id, c.id, d.id])
        model.selectedEditID = nil
        #expect(model.visibleEdits.map { $0.id } == [a.id, c.id])

        model.kindFilter.remove(.filler)
        #expect(model.listReviewProgress.reviewed == 0)
        #expect(model.listReviewProgress.left == 0)
        model.kindFilter.insert(.filler)
        #expect(model.showsEdit(b))

        model.hideReviewed = false
        #expect(model.visibleEdits.count == 5)
    }

    @Test(.timeLimit(.minutes(1))) func judgingWithHideReviewedMovesToTheNextUndecidedEditAndDropsItsRow() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        let a = listed(model, at: 1)
        let b = listed(model, at: 3, decision: .accepted)
        let c = listed(model, at: 5)
        let f = listed(model, at: 7)
        plan.edits = [a, b, c, f]
        model.editsChanged(plan, actionName: "Add Edits")

        model.hideReviewed = true
        model.select(a.id, audition: false)
        model.playhead = 6
        model.judge(a.id, isFiller: true)
        #expect(model.plan?.edits.first { $0.id == a.id }?.decision == .accepted)
        #expect(model.selectedEditID == c.id)
        #expect(model.visibleEdits.map { $0.id } == [c.id, f.id])
        #expect(model.listReviewProgress.left == 2)

        model.judge(c.id, isFiller: false)
        #expect(model.plan?.edits.first { $0.id == c.id }?.decision == .rejected)
        #expect(model.selectedEditID == f.id)
        #expect(model.visibleEdits.map { $0.id } == [f.id])

        model.judge(f.id, isFiller: true)
        #expect(model.selectedEditID == nil)
        #expect(model.visibleEdits.isEmpty)
        #expect(model.listReviewProgress.left == 0)

        model.hideReviewed = false
        #expect(model.visibleEdits.map { $0.id } == [a.id, b.id, c.id, f.id])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func judgingTheLastRowWithHideReviewedWrapsToTheFirstEligibleEdit(isFiller: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        let skipped = listed(model, at: 1, enabled: false)
        let reviewed = listed(model, at: 3, decision: .accepted)
        let first = listed(model, at: 5)
        let later = listed(model, at: 7)
        let last = listed(model, at: 9)
        plan.edits = [skipped, reviewed, first, later, last]
        model.editsChanged(plan, actionName: "Add Edits")

        model.hideReviewed = true
        model.showDisabled = false
        model.select(last.id, audition: false)
        model.judge(last.id, isFiller: isFiller)

        #expect(model.plan?.edits.first { $0.id == last.id }?.decision == (isFiller ? .accepted : .rejected))
        #expect(model.selectedEditID == first.id)
        #expect(model.visibleEdits.map { $0.id } == [first.id, later.id])
        #expect(model.listReviewProgress.left == 2)
    }

    @Test(.timeLimit(.minutes(1))) func hideReviewedKeepsTheSelectedSkippedEditUntilSelectionMoves() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        let first = listed(model, at: 1)
        let second = listed(model, at: 3)
        let third = listed(model, at: 5)
        plan.edits = [first, second, third]
        model.editsChanged(plan, actionName: "Add Edits")

        model.hideReviewed = true
        model.showDisabled = false
        model.select(first.id, audition: false)
        model.playhead = 4
        model.judge(first.id, isFiller: false)
        #expect(model.selectedEditID == second.id)
        #expect(model.visibleEdits.map { $0.id } == [second.id, third.id])
        #expect(model.listReviewProgress.reviewed == 1)

        model.toggle(second.id)
        #expect(model.selectedEditID == second.id)
        #expect(model.visibleEdits.map { $0.id } == [second.id, third.id])
        #expect(model.listReviewProgress.reviewed == 2)
        #expect(model.listReviewProgress.left == 1)

        model.select(third.id, audition: false)
        #expect(model.visibleEdits.map { $0.id } == [third.id])
    }

    @Test(.timeLimit(.minutes(1))) func rejectedEditsCountAsReviewedWithSkippedHidden() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = try await loadedModel(dir)
        var plan = try #require(model.plan)
        let open = listed(model, at: 1)
        var silent = ReviewEdit(FillerProposal(track: 0, score: 0.9, detectedStartSec: 2, detectedEndSec: 3,
                                               coreStartSec: 2, coreEndSec: 3, startSec: 2, endSec: 3,
                                               startFrame: model.frame(2), endFrame: model.frame(3), fadeFrames: 0,
                                               sampleRate: model.rate, context: "isolated", role: "speaker",
                                               otherSpeechFraction: 0, flags: [], tier: .review, isEnabled: false))
        silent.decision = .rejected
        let skipped = listed(model, at: 5, enabled: false, decision: .rejected)
        plan.edits = [open, silent, skipped]
        plan.silenceMutes = [Mute(track: 0, startFrame: silent.startFrame, endFrame: silent.endFrame,
                                  fadeFrames: 0, kind: "silence")]
        model.editsChanged(plan, actionName: "Add Edits")

        model.showDisabled = false
        #expect(model.listReviewProgress.reviewed == 1)
        #expect(model.listReviewProgress.left == 1)
        model.showAlreadySilent = true
        #expect(model.listReviewProgress.reviewed == 2)
        model.kindFilter.remove(.filler)
        #expect(model.listReviewProgress.reviewed == 0)
    }

    @Test(.timeLimit(.minutes(1))) func hideReviewedIsRememberedForTheNextModelInTheWindow() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-list-hide-reviewed-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = try await loadedModel(dir, listDefaults: defaults)
        #expect(!first.hideReviewed)
        first.hideReviewed = true
        #expect(defaults.bool(forKey: MultitrackEditorModel.hideReviewedKey))

        let second = try await loadedModel(dir, listDefaults: defaults)
        #expect(second.hideReviewed)
        var plan = try #require(second.plan)
        let open = listed(second, at: 1)
        let reviewed = listed(second, at: 3, decision: .accepted)
        let later = listed(second, at: 5)
        plan.edits = [open, reviewed, later]
        second.editsChanged(plan, actionName: "Add Edits")
        second.selectedEditID = nil
        #expect(second.visibleEdits.map { $0.id } == [open.id, later.id])

        second.select(open.id, audition: false)
        second.judge(open.id, isFiller: true)
        #expect(second.selectedEditID == later.id)

        second.hideReviewed = false
        #expect(!defaults.bool(forKey: MultitrackEditorModel.hideReviewedKey))
        #expect(!MultitrackEditorModel(listDefaults: defaults).hideReviewed)
        #expect(!MultitrackEditorModel().hideReviewed)
    }

    @Test(.timeLimit(.minutes(1))) func hideReviewedUpdatesInAnAlreadyOpenModel() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = "edit-list-hide-reviewed-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = MultitrackEditorModel(listDefaults: defaults)
        let secondDefaults = try #require(UserDefaults(suiteName: suite))
        let second = try await loadedModel(dir, listDefaults: secondDefaults)
        var plan = try #require(second.plan)
        let open = listed(second, at: 1)
        let reviewed = listed(second, at: 3, decision: .accepted)
        let later = listed(second, at: 5)
        plan.edits = [open, reviewed, later]
        second.editsChanged(plan, actionName: "Add Edits")
        second.select(open.id, audition: false)
        #expect(!second.hideReviewed)
        #expect(second.visibleEdits.map { $0.id } == [open.id, reviewed.id, later.id])

        first.hideReviewed = true
        #expect(second.hideReviewed)
        #expect(second.visibleEdits.map { $0.id } == [open.id, later.id])
        second.judge(open.id, isFiller: true)
        #expect(second.selectedEditID == later.id)

        second.hideReviewed = false
        #expect(!first.hideReviewed)
        #expect(second.visibleEdits.map { $0.id } == [open.id, reviewed.id, later.id])
    }
}
