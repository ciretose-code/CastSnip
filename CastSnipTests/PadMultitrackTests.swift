//
//  PadMultitrackTests.swift
//  CastSnipTests
//
//  The multitrack editor's views build and lay out on the Mac and on iPad.
//

import Foundation
import SwiftUI
import Testing
#if os(macOS)
import AppKit
import AutoEditKit
#else
import UIKit
@_spi(Testing) import AutoEditKit
#endif
@testable import CastSnip

@MainActor
struct PadMultitrackTests {
    private func editor(_ model: MultitrackEditorModel) -> MultitrackEditorView {
        MultitrackEditorView(model: model, windowWidth: 1180, openInEditor: { _, _ in }, close: {})
    }

    @Test func emptyEditorLaysOut() {
        let size = CGSize(width: 1180, height: 820)
        #if os(macOS)
        let host = NSHostingController(rootView: editor(MultitrackEditorModel()))
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.layoutSubtreeIfNeeded()
        #else
        let host = UIHostingController(rootView: editor(MultitrackEditorModel()))
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.layoutIfNeeded()
        #endif
        let fitted = host.sizeThatFits(in: size)
        #expect(fitted.width > 0 && fitted.height > 0)
    }

    #if os(macOS)
    @Test func macEditorKeepsItsMinimumSize() {
        // NSHostingController.sizeThatFits(in: .zero) reports 0×0 for this view.
        // Use the hosting view's layout to measure its fitting size.
        let host = NSHostingView(rootView: editor(MultitrackEditorModel()))
        host.layoutSubtreeIfNeeded()
        let fitted = host.fittingSize
        #expect(fitted.width >= MultitrackEditorView.editorMinimumWidth)
        #expect(fitted.height >= 520)
    }
    #endif

    @Test func editHostTracksNeedsExactlyTwoFiles() {
        #expect(!PadNavigation.canEditHostTracks(selectedCount: 0))
        #expect(!PadNavigation.canEditHostTracks(selectedCount: 1))
        #expect(PadNavigation.canEditHostTracks(selectedCount: 2))
        #expect(!PadNavigation.canEditHostTracks(selectedCount: 3))
    }

    @Test(.timeLimit(.minutes(1))) func contentViewShowsTheEditorForAnOpenEdit() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PadMultitrack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace()
        let model = try await openTracks(in: workspace, folder: folder)
        defer { workspace.closeMultitrack(confirm: false) }
        try #require(model.plan != nil)

        let root = ContentView().environment(AudioFile()).environment(workspace)
        let shown = try showInWindow(root, size: CGSize(width: 1180, height: 820))
        defer { shown.done() }
        // The header's Speed picker.
        let speed = ["1×", "1.25×", "1.5×"]
        var titles: [[String]] = []
        for _ in 0..<20 where !titles.contains(speed) {
            try await Task.sleep(for: .milliseconds(100))
            shown.layout()
            titles = segmentTitles(in: shown.root)
        }
        #expect(titles.contains(speed))
        #expect(workspace.multitrack === model)
    }

    /// Two 2 s tone tracks opened through the workspace. Nothing is saved, transcribed or played.
    private func openTracks(in workspace: Workspace, folder: URL) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        let tone = (0..<Int(rate * 2)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = folder.appendingPathComponent("a.wav"), b = folder.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        // `restore: false`: never ask about (or set aside) a saved edit.
        workspace.openHostTracks([a, b], restore: false)
        let model = try #require(workspace.multitrack)
        // Set before the import's completion can run on the main actor.
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let message) = model.status { Issue.record("import failed: \(message)"); break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(model.status == .ready)
        return model
    }

    #if os(macOS)
    /// Puts the view in an offscreen window. `done` releases it.
    private func showInWindow<V: View>(_ view: V, size: CGSize) throws -> (root: NSView, layout: () -> Void, done: () -> Void) {
        let host = NSHostingController(rootView: view)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentViewController = host
        window.setContentSize(size)
        return (host.view, { host.view.layoutSubtreeIfNeeded() }, { window.contentViewController = nil })
    }

    private func segmentTitles(in view: NSView) -> [[String]] {
        var found = view.subviews.flatMap { segmentTitles(in: $0) }
        if let control = view as? NSSegmentedControl {
            found.append((0..<control.segmentCount).map { control.label(forSegment: $0) ?? "" })
        }
        return found
    }
    #else
    /// Puts the view in a window on the test host's scene. `done` removes it.
    private func showInWindow<V: View>(_ view: V, size: CGSize) throws -> (root: UIView, layout: () -> Void, done: () -> Void) {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        return (window, { window.layoutIfNeeded() }, {
            window.isHidden = true
            window.rootViewController = nil
        })
    }

    private func segmentTitles(in view: UIView) -> [[String]] {
        var found = view.subviews.flatMap { segmentTitles(in: $0) }
        if let control = view as? UISegmentedControl {
            found.append((0..<control.numberOfSegments).map { control.titleForSegment(at: $0) ?? "" })
        }
        return found
    }
    #endif

    #if os(iOS)
    @Test(.timeLimit(.minutes(1))) func resumedPlaybackRestartsTheTransportAndPlayhead() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("PadMultitrack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace()
        let model = try await openTracks(in: workspace, folder: folder)
        defer { workspace.closeMultitrack(confirm: false) }
        let player = try #require(model.player)
        player.setPlaybackRequestObserver { _ in }
        model.playsAudio = true

        let root = ContentView().environment(AudioFile()).environment(workspace)
        let shown = try showInWindow(root, size: CGSize(width: 1180, height: 820))
        defer { shown.done() }
        for _ in 0..<20 where player.playbackChanged == nil {
            shown.layout()
            try await Task.sleep(for: .milliseconds(100))
        }
        let playbackChanged = try #require(player.playbackChanged)

        model.play(from: 0)
        try #require(model.isPlaying)
        player.pause()
        playbackChanged(false)
        for _ in 0..<20 where model.isPlaying {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(!model.isPlaying)

        // Simulate the player having resumed and advanced before it notifies the editor.
        try player.play(from: model.frame(1))
        playbackChanged(true)
        for _ in 0..<20 where model.playhead < 1 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(model.isPlaying)
        #expect(model.playhead == 1)
        model.togglePlay()
        #expect(!player.isPlaying)
    }

    @Test func hostTracksHintNamesBothTracksAndSaysASavedEditContinues() {
        let a = URL(fileURLWithPath: "/tmp/a.wav"), b = URL(fileURLWithPath: "/tmp/b.wav")
        let hint = ImportedListView.hostTracksHint([b, a])
        #expect(hint == "Host tracks: a.wav (A), b.wav (B). A saved edit of these tracks continues where you left off.")
        #expect(!hint.contains("comes later"))
    }
    #endif
}

/// Closing an edit. Without detaching (the Mac), work that finishes later is still saved.
/// A detaching edit (iPad) stays open while it renders or cannot save, and writes nothing once closed.
@MainActor
struct EditorCloseTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("editor-close-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func waitReady(_ model: MultitrackEditorModel) async throws {
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let m) = model.status { Issue.record("editor failed: \(m)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
    }

    /// Two 20 s tone tracks with one confident, applied, undecided filler. Reviews go to `dir/Reviews`.
    private func loadedModel(_ dir: URL, detaches: Bool) async throws -> (model: MultitrackEditorModel, log: URL) {
        let rate = 8000.0
        let tone = (0..<Int(rate * 20)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone.map { $0 * 0.5 }, rate: rate, to: b)
        let name = "EditorCloseTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let model = MultitrackEditorModel(settings: AutoEditSettingsStore(defaults: defaults))
        model.detachesOnClose = detaches
        model.reviewsFolder = dir.appendingPathComponent("Reviews", isDirectory: true)
        model.savesReviews = true
        model.transcribesInBackground = false
        model.playsAudio = false
        model.importTracks([a, b], restore: false)
        try await waitReady(model)
        var plan = try #require(model.plan)
        plan.edits = [ReviewEdit(FillerProposal(track: 0, score: 0.9, detectedStartSec: 2, detectedEndSec: 3,
                                                coreStartSec: 2, coreEndSec: 3, startSec: 2, endSec: 3,
                                                startFrame: model.frame(2), endFrame: model.frame(3), fadeFrames: 0,
                                                sampleRate: model.rate, context: "isolated", role: "speaker",
                                                otherSpeechFraction: 0, flags: [], tier: .auto, isEnabled: true))]
        model.editsChanged(plan, actionName: "Add Detection")
        return (model, model.reviewsFolder.appendingPathComponent(ReviewLog.fileName(for: plan.sources)))
    }

    /// Starts a pass that adds `gap` once `release` finishes. `finished` ends when the result is ready.
    private func runHeldPass(_ model: MultitrackEditorModel, adding gap: Gap)
        -> (release: AsyncStream<Void>.Continuation, finished: AsyncStream<Void>) {
        let (held, release) = AsyncStream<Void>.makeStream()
        let (finished, finish) = AsyncStream<Void>.makeStream()
        model.run("Running pass…", actionName: "Run Pass") { _, plan in
            var wait = held.makeAsyncIterator()
            _ = await wait.next()
            var result = plan
            result.gaps.append(gap)
            result.updateSegments()
            finish.finish()
            return result
        }
        return (release, finished)
    }

    private func outputFolder(_ dir: URL) throws -> URL {
        let out = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        return out
    }

    @Test(.timeLimit(.minutes(1))) func closeWithoutDetachingStillRecordsAnExportThatFinishesLater() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, log) = try await loadedModel(dir, detaches: false)
        defer { model.savesReviews = false }

        model.export(.twoTracks(directory: try outputFolder(dir))) { _ in }
        #expect(model.close(), "without detaching, close never refuses")
        #expect(!model.isClosed)
        let atClose = try ReviewLog.read(log)
        #expect(!atClose.exported, "close saved the edit before the render ended")
        try await waitReady(model)

        let saved = try ReviewLog.read(log)
        #expect(saved.exported)
        #expect(saved.counts["implicit_positive"] == 1)
    }

    @Test(.timeLimit(.minutes(1))) func closeWithoutDetachingStillInstallsAndSavesAPassThatFinishesLater() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, log) = try await loadedModel(dir, detaches: false)
        defer { model.savesReviews = false }
        let gap = Gap(atFrame: model.frame(5), lengthFrames: model.frame(2))
        let pass = runHeldPass(model, adding: gap)
        defer { pass.release.finish() }
        try #require(model.isBusy)

        #expect(model.close())
        #expect(!model.isClosed)
        pass.release.finish()
        try await waitReady(model)
        #expect(model.plan?.gaps == [gap], "the pass result is installed")

        // The delayed save (0.5 s) writes it.
        for _ in 0..<100 where (try? ReviewLog.read(log))?.gaps != [gap] {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let saved = try ReviewLog.read(log)
        #expect(saved.gaps == [gap])
    }

    @Test(.timeLimit(.minutes(1))) func aDetachingEditStaysOpenWhileItRenders() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, log) = try await loadedModel(dir, detaches: true)
        defer { model.savesReviews = false }

        model.export(.twoTracks(directory: try outputFolder(dir))) { _ in }
        #expect(!model.close())
        #expect(model.isRendering)
        #expect(!model.isClosed)
        try await waitReady(model)

        #expect(!model.isRendering)
        #expect(model.close())
        #expect(model.isClosed)
        let saved = try ReviewLog.read(log)
        #expect(saved.exported)
    }

    @Test(.timeLimit(.minutes(1))) func aPassThatFinishesAfterADetachingCloseWritesNothing() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, log) = try await loadedModel(dir, detaches: true)
        defer { model.savesReviews = false }
        let gap = Gap(atFrame: model.frame(5), lengthFrames: model.frame(2))
        let pass = runHeldPass(model, adding: gap)
        defer { pass.release.finish() }
        try #require(model.isBusy)

        #expect(model.close())
        #expect(model.isClosed)
        let before = try Data(contentsOf: log)

        // Any save from here on would differ because the view has moved and the pass adds a gap.
        model.viewStart = 1
        model.scheduleReviewSave()
        pass.release.finish()
        for await _ in pass.finished {}
        // Longer than both save delays (0.5 s for edits, 1.5 s for the view).
        try await Task.sleep(nanoseconds: 2_500_000_000)

        #expect(model.plan?.gaps.isEmpty == true, "the pass result is not installed")
        let after = try Data(contentsOf: log)
        #expect(after == before)
    }

    @Test(.timeLimit(.minutes(1))) func aDetachingEditStaysOpenWhenItsSaveFails() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, log) = try await loadedModel(dir, detaches: true)
        defer { model.savesReviews = false }
        let folder = model.reviewsFolder
        let blocker = dir.appendingPathComponent("not-a-folder")
        try Data("x".utf8).write(to: blocker)

        model.reviewsFolder = blocker
        #expect(!model.close())
        #expect(!model.isClosed)
        #expect(!model.isRendering)
        #expect(model.reviewSaveError != nil)

        model.reviewsFolder = folder
        #expect(model.close())
        #expect(model.isClosed)
        #expect(FileManager.default.fileExists(atPath: log.path))
    }

    @Test(.timeLimit(.minutes(1))) func anImportThatFinishesAfterADetachingCloseIsDropped() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, detaches: true)
        defer { model.savesReviews = false }

        model.importTracks(model.trackURLs, restore: false)
        try #require(model.plan == nil && model.isBusy)
        #expect(model.close())
        // An import that was not dropped would install its plan well inside this wait.
        for _ in 0..<40 where model.plan == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(model.plan == nil)
        #expect(model.isBusy)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func anImportBacksUpAnEmptyReviewOnlyIfTheEditStaysOpen(closeDuringImport: Bool) async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, log) = try await loadedModel(dir, detaches: true)
        defer { model.savesReviews = false }

        model.clearEdits(of: .filler)
        model.setTrackGain(0, dB: 4)
        model.saveReviewNow()
        try #require(model.reviewLogURL == log)
        model.setTrackGain(0, dB: 0)
        model.saveReviewNow()
        let saved = try ReviewLog.read(log)
        try #require(saved.records.isEmpty && saved.trackOffsetDB == [0, 0])
        let before = try Data(contentsOf: log)

        model.importTracks(model.trackURLs)
        try #require(model.plan == nil && model.isBusy)
        if closeDuringImport {
            try #require(model.close())
            try await Task.sleep(nanoseconds: 2_000_000_000)
        } else {
            try await waitReady(model)
        }

        let files = try FileManager.default.contentsOfDirectory(at: model.reviewsFolder, includingPropertiesForKeys: nil)
        if closeDuringImport {
            #expect(files.map { $0.lastPathComponent } == [log.lastPathComponent])
            let after = try Data(contentsOf: log)
            #expect(after == before)
        } else {
            let backup = try #require(files.first)
            #expect(files.count == 1 && backup.pathExtension == "bak")
            let after = try Data(contentsOf: backup)
            #expect(after == before)
        }
    }

    @Test(.timeLimit(.minutes(1))) func anOldSaveErrorDoesNotKeepAnEditWithNothingToSaveOpen() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, _) = try await loadedModel(dir, detaches: true)
        defer { model.savesReviews = false }
        let blocker = dir.appendingPathComponent("not-a-folder")
        try Data("x".utf8).write(to: blocker)
        model.reviewsFolder = blocker
        try #require(!model.close() && model.reviewSaveError != nil && model.reviewLogURL == nil)

        var plan = try #require(model.plan)
        plan.edits = []
        model.editsChanged(plan, actionName: "Remove Detection")
        #expect(model.close(), "nothing is left to save and nothing was ever written")
    }
}
