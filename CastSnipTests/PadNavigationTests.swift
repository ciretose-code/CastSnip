//
//  PadNavigationTests.swift
//  CastSnipTests
//
//  iPad navigation: Open in… switches episodes, a launch URL beats restoring the last
//  episode, a tap in the Imported list opens the file, and a Save that has to encode waits
//  for the encode before leaving.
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

    @Test func saveThatEncodesLeavesOnlyOnceTheMP3IsWritten() {
        let save = SaveByEncoding()
        var results: [Bool] = []
        save.begin { results.append($0) }
        #expect(results.isEmpty, "nothing happens while the encode options are up")
        // Encode was tapped, so the sheet closes while the encode is still running.
        save.encodeStarted()
        save.optionsClosed()
        #expect(results.isEmpty)
        #expect(save.isWaiting)
        save.finish(saved: true)
        #expect(results == [true], "go on to Episodes or the next file")
        save.finish(saved: true)
        save.optionsClosed()
        #expect(results == [true], "resolved once")
        #expect(!save.isWaiting)
    }

    @Test func saveThatEncodesStaysWhenTheEncodeDoesNotHappen() {
        // The options were cancelled or swiped away.
        let cancelled = SaveByEncoding()
        var cancellationResults: [Bool] = []
        cancelled.begin { cancellationResults.append($0) }
        cancelled.optionsClosed()
        #expect(cancellationResults == [false])

        // The encode failed or the silence warning was declined.
        let failed = SaveByEncoding()
        var failureResults: [Bool] = []
        failed.begin { failureResults.append($0) }
        failed.encodeStarted()
        failed.optionsClosed()
        failed.finish(saved: false)
        #expect(failureResults == [false])

        // A newer Save replaces one still waiting.
        let replaced = SaveByEncoding()
        var first: [Bool] = []
        var second: [Bool] = []
        replaced.begin { first.append($0) }
        replaced.begin { second.append($0) }
        #expect(first == [false])
        #expect(second.isEmpty)
    }

    @Test func encodeFromTheMenuDoesNotHoldALaterSave() {
        let save = SaveByEncoding()
        // Encode to MP3… was chosen without a Save waiting.
        save.encodeStarted()
        save.optionsClosed()
        save.finish(saved: true)
        #expect(!save.isWaiting)
        var results: [Bool] = []
        save.begin { results.append($0) }
        save.optionsClosed()
        #expect(results == [false])
    }

    @Test func autosaveOnlyWritesTheLoadedEpisodeIntoItsOwnFile() {
        // steady state: the window is on the loaded file
        #expect(PadNavigation.autosaveTarget(window: mp3, loaded: mp3) == mp3)
        #expect(PadNavigation.autosaveTarget(window: nil, loaded: mp3) == mp3)
        // another file was just opened and is still loading: the old episode must not be
        // written into the new file, and there is nowhere else it should go without asking
        let next = URL(fileURLWithPath: "/tmp/Imported/next.mp3")
        #expect(PadNavigation.autosaveTarget(window: next, loaded: mp3) == nil)
        // nothing loaded: nothing to write
        #expect(PadNavigation.autosaveTarget(window: next, loaded: nil) == nil)
        // the same file spelled two ways is still the same file
        let dotted = URL(fileURLWithPath: "/tmp/Imported/../Imported/mostlysecurity464.mp3")
        #expect(PadNavigation.autosaveTarget(window: dotted, loaded: mp3) == mp3)
    }

    @Test func droppedFileNameCannotLeaveTheHoldingFolder() {
        let temp = URL(fileURLWithPath: "/tmp/provider/CFNetworkDownload_x.mp3")
        #expect(PadNavigation.stagedDropName(suggested: "Episode 12", temporary: temp) == "Episode 12.mp3")
        #expect(PadNavigation.stagedDropName(suggested: nil, temporary: temp) == "CFNetworkDownload_x.mp3")
        for hostile in ["../../Documents/Imported/episode", "/var/mobile/episode", "a/b/../../../episode", "..", "../", "/", ""] {
            let name = PadNavigation.stagedDropName(suggested: hostile, temporary: temp)
            #expect(!name.contains("/"), "\(hostile) gave \(name)")
            #expect(name != ".." && name != "." && !name.isEmpty)
            let holding = URL(fileURLWithPath: "/tmp/Dropped-1", isDirectory: true)
            #expect(holding.appendingPathComponent(name).standardizedFileURL.deletingLastPathComponent().path == holding.standardizedFileURL.path)
        }
        #expect(PadNavigation.stagedDropName(suggested: "../../Documents/Imported/episode", temporary: temp) == "episode.mp3")
        #expect(PadNavigation.stagedDropName(suggested: "notes", temporary: URL(fileURLWithPath: "/tmp/x")) == "notes")
    }

    @Test func droppedFileNameKeepsASuggestedExtensionOnce() {
        let temp = URL(fileURLWithPath: "/tmp/provider/CFNetworkDownload_x.mp3")
        let staged = PadNavigation.stagedDropName(suggested: "pod42.mp3", temporary: temp)
        #expect(staged == "pod42.mp3")
        #expect(ShowAutofillStore.parse(staged)?.prefix == "pod")
        #expect(ShowAutofillStore.parse(staged)?.episode == "42")
        #expect(PadNavigation.stagedDropName(suggested: "POD42.MP3", temporary: temp) == "POD42.MP3")
        #expect(PadNavigation.stagedDropName(suggested: "pod42", temporary: temp) == "pod42.mp3")
        #expect(PadNavigation.stagedDropName(suggested: "Episode 1.5", temporary: temp) == "Episode 1.5.mp3")
    }

    @Test func droppedFileNameUsesTheProviderTypeForATemporarySuffix() {
        let temp = URL(fileURLWithPath: "/tmp/provider/download.tmp")
        let staged = PadNavigation.stagedDropName(suggested: "pod42.mp3", temporary: temp, typeIdentifier: "public.mp3")
        #expect(staged == "pod42.mp3")
        #expect(ImportedFilesStore.isAudio(temp.deletingLastPathComponent().appendingPathComponent(staged)))
        #expect(ShowAutofillStore.parse(staged)?.episode == "42")
        #expect(PadNavigation.stagedDropName(suggested: "pod42", temporary: temp, typeIdentifier: "public.mp3") == "pod42.mp3")
        #expect(PadNavigation.stagedDropName(suggested: nil, temporary: temp, typeIdentifier: "public.mp3") == "download.mp3")
        #expect(PadNavigation.stagedDropName(suggested: "pod42.mp3", temporary: temp) == "pod42.mp3")
    }

    @Test func droppedFileNameKeepsEquivalentAudioExtensionsAndCorrectsMismatches() {
        let aiffTemp = URL(fileURLWithPath: "/tmp/provider/drop.aiff")
        #expect(PadNavigation.stagedDropName(suggested: "pod42.aif", temporary: aiffTemp, typeIdentifier: "public.aiff-audio") == "pod42.aif")
        let wavTemp = URL(fileURLWithPath: "/tmp/provider/drop.wav")
        #expect(PadNavigation.stagedDropName(suggested: "pod42.wave", temporary: wavTemp) == "pod42.wave")
        #expect(PadNavigation.stagedDropName(suggested: "pod42.mp3", temporary: wavTemp) == "pod42.wav")
        #expect(PadNavigation.stagedDropName(suggested: "Episode 1.5", temporary: wavTemp) == "Episode 1.5.wav")
        #expect(PadNavigation.stagedDropName(suggested: "pod42.wav", temporary: wavTemp, typeIdentifier: "public.mp3") == "pod42.mp3")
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
