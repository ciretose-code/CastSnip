//
//  PadNavigationTests.swift
//  CastSnipTests
//
//  iPad navigation: Open in… switches episodes, a launch URL beats restoring the last
//  episode, and a tap in the Imported list opens the file.
//

import Foundation
import Testing
@testable import CastSnip

@MainActor
struct PadNavigationTests {
    private let mp3 = URL(fileURLWithPath: "/tmp/Imported/mostlysecurity464.mp3")
    private let wav = URL(fileURLWithPath: "/tmp/Imported/jon_episode_464.wav")

    @Test func openInOfAnMP3OpensItAndOtherAudioShowsInImported() {
        #expect(PadNavigation.incoming(mp3) == .openInEditor(mp3))
        #expect(PadNavigation.incoming(wav) == .showInImported(wav))
    }

    @Test func openInWhileAnEpisodeIsOpenSwitchesEpisodes() {
        // no edits: switch right away
        #expect(PadNavigation.leave(hasUnsavedChanges: false, canAutosave: true) == [.leave])
        // edits on the app's own MP3 copy: saved first, then switch (no prompt)
        #expect(PadNavigation.leave(hasUnsavedChanges: true, canAutosave: true) == [.autosave, .leave])
        // edits that can't be written in place: ask
        #expect(PadNavigation.leave(hasUnsavedChanges: true, canAutosave: false) == [.ask])
    }

    @Test func autosaveThatFailsAsksInsteadOfLeaving() {
        let plan = PadNavigation.leave(hasUnsavedChanges: true, canAutosave: true)
        #expect(plan.first == .autosave)
        let rest = Array(plan.dropFirst())
        // written: carry on and leave
        #expect(PadNavigation.afterAutosave(written: true, remaining: rest) == [.leave])
        // not written: the edits are still only in memory, so ask; never leave
        #expect(PadNavigation.afterAutosave(written: false, remaining: rest) == [.ask])
        #expect(!PadNavigation.afterAutosave(written: false, remaining: [.leave, .leave]).contains(.leave))
    }

    @Test func coldLaunchWithAURLBeatsRestore() {
        let gate = LaunchRestoreGate()
        gate.noteIncoming()
        #expect(!gate.shouldRestore(somethingOpen: false), "the incoming file wins")

        let plain = LaunchRestoreGate()
        #expect(plain.shouldRestore(somethingOpen: false), "a plain launch restores")
        #expect(!plain.shouldRestore(somethingOpen: false), "only once")

        let opened = LaunchRestoreGate()
        #expect(!opened.shouldRestore(somethingOpen: true), "something was opened during the grace period")
    }

    @Test func tappingAnImportedFileOpensItAndSelectModePairsTwo() {
        var selection = Set<URL>()
        #expect(PadNavigation.tap(mp3, selecting: false, selection: &selection) == mp3)
        #expect(selection.isEmpty)

        let third = URL(fileURLWithPath: "/tmp/Imported/mostly_eric_464.wav")
        #expect(PadNavigation.tap(mp3, selecting: true, selection: &selection) == nil)
        #expect(PadNavigation.tap(wav, selecting: true, selection: &selection) == nil)
        #expect(PadNavigation.tap(third, selecting: true, selection: &selection) == nil)
        #expect(selection == [mp3, wav], "at most two host tracks")
        _ = PadNavigation.tap(mp3, selecting: true, selection: &selection)
        #expect(selection == [wav])
    }
}
