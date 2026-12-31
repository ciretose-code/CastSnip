//
//  AudibleSectionTests.swift
//  CastSnipTests
//
//  An audible stretch of a track can be selected, its edges dragged (moving the mute beside
//  them) and the whole clip moved, like a Remove Silence mute.
//

import Foundation
import Testing
@_spi(Testing) import AutoEditKit
@testable import CastSnip

@MainActor
struct AudibleSectionTests {
    private let rate = 8000.0

    /// Two 20 s tone tracks; track A muted 2–5 s and 10–12 s by Remove Silence.
    private func model(in dir: URL) async throws -> (MultitrackEditorModel, UndoManager) {
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone, rate: rate, to: b)
        let m = MultitrackEditorModel(settings: .shared)
        m.savesReviews = false; m.transcribesInBackground = false; m.playsAudio = false
        let undo = UndoManager()
        undo.groupsByEvent = false
        m.undoManager = undo
        m.importTracks([a, b], restore: false)
        for _ in 0..<200 where m.status != .ready { try await Task.sleep(nanoseconds: 50_000_000) }
        try #require(m.status == .ready)
        var plan = try #require(m.plan)
        plan.silenceMutes = [Mute(track: 0, startFrame: Int64(2 * rate), endFrame: Int64(5 * rate), fadeFrames: 0, kind: "silence"),
                             Mute(track: 0, startFrame: Int64(10 * rate), endFrame: Int64(12 * rate), fadeFrames: 0, kind: "silence")]
        undo.beginUndoGrouping()
        m.editsChanged(plan, actionName: "Test Silence")
        undo.endUndoGrouping()
        return (m, undo)
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audible-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func secs(_ f: Int64) -> Double { Double(f) / rate }

    @Test(.timeLimit(.minutes(1))) func draggingAnEdgeMovesTheMuteBesideIt() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (m, undo) = try await model(in: dir)
        let section = try #require(m.plan?.audibleSection(track: 0, at: Int64(7 * rate)))
        #expect(section == Int64(5 * rate)..<Int64(10 * rate))
        m.selectedAudible = .init(track: 0, startFrame: section.lowerBound, endFrame: section.upperBound)

        undo.beginUndoGrouping()
        #expect(m.beginDrag())
        m.setAudibleBounds(start: 4)            // pull the start out: the first mute shrinks to 2–4
        m.setAudibleBounds(end: 11)             // push the end out: the second mute shrinks to 11–12
        m.endAudibleDrag()
        undo.endUndoGrouping()
        var mutes = try #require(m.plan?.silenceMutes)
        #expect(mutes.map { secs($0.startFrame) } == [2, 11])
        #expect(mutes.map { secs($0.endFrame) } == [4, 12])
        #expect(m.selectedAudible.map { secs($0.startFrame) } == 4)
        #expect(m.selectedAudible.map { secs($0.endFrame) } == 11)

        undo.beginUndoGrouping()
        #expect(m.beginDrag())
        m.setAudibleBounds(start: 6)            // push it in: the first mute grows to 2–6
        m.setAudibleBounds(end: 9)              // and the second to 9–12
        m.endAudibleDrag()
        undo.endUndoGrouping()
        mutes = try #require(m.plan?.silenceMutes)
        #expect(mutes.map { secs($0.endFrame) } == [6, 12])
        #expect(mutes.map { secs($0.startFrame) } == [2, 9])

        undo.undo()                              // one undo step takes the whole second drag back
        #expect(try #require(m.plan?.silenceMutes).map { secs($0.endFrame) } == [4, 12])
    }

    @Test(.timeLimit(.minutes(1))) func pullingPastAMuteRemovesItAndAnOpenEdgeAddsOne() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (m, undo) = try await model(in: dir)
        func endDrag() { undo.beginUndoGrouping(); m.endAudibleDrag(); undo.endUndoGrouping() }
        // Pull the start of the 5–10 s section all the way back over the first mute: it goes.
        m.selectedAudible = .init(track: 0, startFrame: Int64(5 * rate), endFrame: Int64(10 * rate))
        #expect(m.beginDrag())
        m.setAudibleBounds(start: 0.5)
        #expect(m.plan?.silenceMutes.count == 1)
        #expect(m.selectedAudible.map { secs($0.startFrame) } == 2)
        endDrag()

        // Track B has no mutes: its whole 0–20 s is one section. Pushing the start in adds a mute.
        m.selectedAudible = .init(track: 1, startFrame: 0, endFrame: Int64(20 * rate))
        #expect(m.beginDrag())
        m.setAudibleBounds(start: 3)
        let added = try #require(m.plan?.silenceMutes.first { $0.track == 1 })
        #expect(secs(added.startFrame) == 0 && secs(added.endFrame) == 3)
        m.setAudibleBounds(start: -1)            // can't pull past the track's start
        #expect(m.selectedAudible.map { secs($0.startFrame) } == 0)
        #expect(m.plan?.silenceMutes.contains { $0.track == 1 } == false)   // back to nothing muted
        endDrag()
    }

    @Test(.timeLimit(.minutes(1))) func selectingOneThingClearsTheOther() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (m, _) = try await model(in: dir)
        m.selectedAudible = .init(track: 0, startFrame: Int64(5 * rate), endFrame: Int64(10 * rate))
        m.selectedSilence = .init(track: 0, startFrame: Int64(2 * rate), endFrame: Int64(5 * rate))
        #expect(m.selectedAudible == nil)
        m.selectedAudible = .init(track: 0, startFrame: Int64(5 * rate), endFrame: Int64(10 * rate))
        #expect(m.selectedSilence == nil)
    }

    /// Select A's 5–10 s section and drag it out to 4–11 s as one undo step. Returns the plan
    /// before the drag (what Undo puts back) and after it (what Redo puts back).
    private func resizeSection(_ m: MultitrackEditorModel, _ undo: UndoManager) throws -> (before: EditPlan, after: EditPlan) {
        let before = try #require(m.plan)
        m.selectedAudible = .init(track: 0, startFrame: Int64(5 * rate), endFrame: Int64(10 * rate))
        undo.beginUndoGrouping()
        defer { undo.endUndoGrouping() }
        try #require(m.beginDrag())
        m.setAudibleBounds(start: 4)
        m.setAudibleBounds(end: 11)
        m.endAudibleDrag()
        return (before, try #require(m.plan))
    }

    @Test(.timeLimit(.minutes(1))) func undoClearsASectionTheRestoredPlanDoesNotHave() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (m, undo) = try await model(in: dir)
        let (before, after) = try resizeSection(m, undo)
        let sel = try #require(m.selectedAudible)
        #expect(secs(sel.startFrame) == 4 && secs(sel.endFrame) == 11)
        #expect(after.audibleSection(track: 0, at: sel.startFrame) == Int64(4 * rate)..<Int64(11 * rate))
        // The plan Undo puts back has 5–10 s there, and mutes 4 s.
        #expect(before.audibleSection(track: 0, at: Int64(7 * rate)) == Int64(5 * rate)..<Int64(10 * rate))
        #expect(before.audibleSection(track: 0, at: sel.startFrame) == nil)

        undo.undo()
        #expect(m.plan?.silenceMutes == before.silenceMutes)
        #expect(m.selectedAudible == nil)
    }

    @Test(.timeLimit(.minutes(1))) func undoKeepsASectionTheRestoredPlanStillHas() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (m, undo) = try await model(in: dir)
        let section = Int64(5 * rate)..<Int64(10 * rate)
        let selection = MultitrackEditorModel.AudibleSelection(track: 0, startFrame: section.lowerBound, endFrame: section.upperBound)
        m.selectedAudible = selection
        // A mute on the same track, away from the section.
        var p = try #require(m.plan)
        p.silenceMutes.append(Mute(track: 0, startFrame: Int64(15 * rate), endFrame: Int64(17 * rate), fadeFrames: 0, kind: "silence"))
        undo.beginUndoGrouping()
        m.editsChanged(p, actionName: "Test Silence")
        undo.endUndoGrouping()
        #expect(m.plan?.silenceMutes.count == 3)
        #expect(m.plan?.audibleSection(track: 0, at: section.lowerBound) == section)
        #expect(m.selectedAudible == selection)

        undo.undo()
        #expect(m.plan?.silenceMutes.count == 2)
        #expect(m.plan?.audibleSection(track: 0, at: section.lowerBound) == section)
        #expect(m.selectedAudible == selection)
    }

    @Test(.timeLimit(.minutes(1))) func redoClearsASectionTheRedonePlanDoesNotHave() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (m, undo) = try await model(in: dir)
        let (before, after) = try resizeSection(m, undo)
        undo.undo()
        #expect(m.plan?.silenceMutes == before.silenceMutes)
        #expect(m.selectedAudible == nil)
        // Select the 5–10 s section of the restored plan. Redo brings back 4–11 s, so it goes.
        let section = try #require(m.plan?.audibleSection(track: 0, at: Int64(7 * rate)))
        #expect(section == Int64(5 * rate)..<Int64(10 * rate))
        let selection = MultitrackEditorModel.AudibleSelection(track: 0, startFrame: section.lowerBound, endFrame: section.upperBound)
        m.selectedAudible = selection
        #expect(m.selectedAudible == selection)
        #expect(after.audibleSection(track: 0, at: section.lowerBound) == Int64(4 * rate)..<Int64(11 * rate))

        undo.redo()
        #expect(m.plan?.silenceMutes == after.silenceMutes)
        #expect(m.selectedAudible == nil)
    }

    @Test(.timeLimit(.minutes(1))) func theMoveHandleMovesTheWholeClip() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (m, undo) = try await model(in: dir)
        // What the handle does: select the section as a range, then drop it somewhere else.
        m.rangeSelection = .init(track: 0, start: 5, end: 10)
        undo.beginUndoGrouping()
        m.moveSelection(toOutput: Int64(14 * rate))
        undo.endUndoGrouping()
        let move = try #require(m.plan?.moves.first)
        #expect(move.track == 0 && secs(move.startFrame) == 5 && secs(move.endFrame) == 10)
        #expect(m.selectedMoveID == move.id)
        #expect(m.plan.map { secs($0.destination(move)) } == 14)
    }
}
