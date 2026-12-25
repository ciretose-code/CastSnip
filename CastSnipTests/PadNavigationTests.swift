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
        // edits that can't be written in place: keep the draft before leaving
        #expect(PadNavigation.leave(hasUnsavedChanges: true, canAutosave: false) == [.keepDraft, .leave])
    }

    @Test func autosaveThatFailsTriesKeepingTheDraft() throws {
        let plan = PadNavigation.leave(hasUnsavedChanges: true, canAutosave: true)
        #expect(plan.first == .autosave)
        let rest = Array(plan.dropFirst())
        // written: carry on and leave
        #expect(PadNavigation.afterAutosave(written: true, remaining: rest) == [.leave])
        #expect(PadNavigation.afterAutosave(written: false, remaining: rest) == [.keepDraft, .leave])
        let draftSteps = PadNavigation.leave(hasUnsavedChanges: true, canAutosave: false)
        try #require(draftSteps.first == .keepDraft)
        let afterDraft = Array(draftSteps.dropFirst())
        #expect(PadNavigation.afterKeepingDraft(written: true, remaining: afterDraft) == [.leave])
        #expect(PadNavigation.afterKeepingDraft(written: false, remaining: afterDraft) == [.ask])
    }

    @Test func saveThatEncodesLeavesOnlyOnceTheMP3IsWritten() {
        let save = SaveByEncoding()
        let request = UUID()
        var results: [Bool] = []
        save.begin(request) { results.append($0) }
        #expect(results.isEmpty, "nothing happens while the encode options are up")
        // Encode was tapped, so the sheet closes while the encode is still running.
        #expect(save.encodeStarted(request))
        save.optionsClosed(request)
        #expect(results.isEmpty)
        #expect(save.isWaiting)
        save.finish(request, written: mp3, includeTags: true)
        #expect(results == [true], "go on to Episodes or the next file")
        save.finish(request, written: mp3, includeTags: true)
        save.optionsClosed(request)
        #expect(results == [true], "resolved once")
        #expect(!save.isWaiting)
    }

    @Test func saveThatEncodesStaysWhenTheEncodeDoesNotHappen() {
        let save = SaveByEncoding()
        let cancelled = UUID()
        let failed = UUID()
        // The options were cancelled or swiped away.
        var cancellationResults: [Bool] = []
        save.begin(cancelled) { cancellationResults.append($0) }
        save.optionsClosed(cancelled)
        #expect(cancellationResults == [false])

        // The encode failed or the silence warning was declined.
        var failureResults: [Bool] = []
        save.begin(failed) { failureResults.append($0) }
        #expect(save.encodeStarted(failed))
        save.optionsClosed(failed)
        save.finish(failed, saved: false)
        #expect(failureResults == [false])
    }

    @Test func untaggedMP3AndAACDoNotFinishSavingEdits() {
        let save = SaveByEncoding()
        let untagged = UUID()
        let fallback = UUID()
        var results: [Bool] = []
        save.begin(untagged) { results.append($0) }
        #expect(save.encodeStarted(untagged))
        save.finish(untagged, written: mp3, includeTags: false)

        save.begin(fallback) { results.append($0) }
        #expect(save.encodeStarted(fallback))
        let aac = mp3.deletingPathExtension().appendingPathExtension("m4a")
        save.finish(fallback, written: aac, includeTags: true)
        #expect(results == [false, false])
    }

    @Test func earlierMenuEncodeCannotCompleteALaterSave() {
        let save = SaveByEncoding()
        let request = UUID()
        var results: [Bool] = []
        #expect(save.canOpenOutput(for: nil))
        save.begin(request) { results.append($0) }
        #expect(!save.canOpenOutput(for: nil))
        save.finish(nil, written: mp3, includeTags: true)
        #expect(results.isEmpty)
        #expect(save.encodeStarted(request))
        #expect(save.canOpenOutput(for: request))
        save.finish(request, written: mp3, includeTags: true)
        #expect(results == [true])
    }

    @Test func replacedSaveCannotCompleteOrDismissNewerSave() {
        let save = SaveByEncoding()
        let first = UUID(), second = UUID()
        var firstResults: [Bool] = [], secondResults: [Bool] = []
        save.begin(first) { firstResults.append($0) }
        #expect(save.encodeStarted(first))
        save.begin(second) { secondResults.append($0) }
        #expect(!save.canOpenOutput(for: first))
        save.optionsClosed(first)
        save.finish(first, written: mp3, includeTags: true)
        #expect(firstResults == [false])
        #expect(secondResults.isEmpty)
        save.optionsClosed(second)
        #expect(secondResults == [false])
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

    @Test func aRecordedEpisodeShowsLoadingBeforeRestore() throws {
        let suite = "episode-launch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let episode = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).mp3")
        try Data().write(to: episode)
        defer { try? FileManager.default.removeItem(at: episode) }
        SessionRestore.save(url: episode, playhead: 7, defaults: defaults)
        try #require(SessionRestore.load(defaults: defaults)?.url.standardizedFileURL == episode.standardizedFileURL)
        try #require(SessionRestore.multitrack(defaults: defaults) == nil)

        #if os(iOS)
        let app = CastSnipApp(launchDefaults: defaults)
        let gate = app.workspace.restoreGate
        #else
        let gate = LaunchRestoreGate(defaults: defaults)
        #endif
        #expect(gate.loading == .episode)
        #expect(!gate.decided)
        #expect(SessionRestore.load(defaults: defaults)?.playhead == 7)

        #if os(iOS)
        try FileManager.default.removeItem(at: episode)
        try #require(SessionRestore.load(defaults: defaults) == nil)
        app.restoreAfterLaunch()
        #expect(gate.loading == nil)
        #expect(app.podcastAudioFile.podcast.url == nil)
        #endif
    }

    @Test(arguments: [false, true])
    func noAvailableRecordStartsWithoutLoading(missingEpisode: Bool) throws {
        let suite = "empty-launch-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        if missingEpisode {
            let episode = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).mp3")
            try Data().write(to: episode)
            defer { try? FileManager.default.removeItem(at: episode) }
            SessionRestore.save(url: episode, playhead: 7, defaults: defaults)
            try #require(SessionRestore.load(defaults: defaults)?.playhead == 7)
            try FileManager.default.removeItem(at: episode)
        }
        try #require(SessionRestore.load(defaults: defaults) == nil)
        try #require(SessionRestore.multitrack(defaults: defaults) == nil)

        #if os(iOS)
        let app = CastSnipApp(launchDefaults: defaults)
        let gate = app.workspace.restoreGate
        #else
        let gate = LaunchRestoreGate(defaults: defaults)
        #endif
        #expect(!gate.decided)
        #expect(gate.loading == nil)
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
