//
//  BackgroundWorkTests.swift
//  CastSnipTests
//
//  A stand-in continued-processing task records completion results.
//

import Foundation
import AutoEditKit
import Observation
import Testing
#if os(iOS)
import UIKit
#endif
@testable import CastSnip

@MainActor
struct BackgroundWorkTests {
    final class FakeContinuedTask: ContinuedTaskHandle {
        let progress = Progress()
        var completions: [Bool] = []
        func setTaskCompleted(success: Bool) { completions.append(success) }
    }

    @Test func expiredContinuedTaskIsCompletedAsFailed() {
        let work = BackgroundWork()
        var cancelled = false
        var resumed = false
        let job = work.begin("Encoding show.mp3", cancel: { cancelled = true }, resume: {
            resumed = true
            work.begin("Encoding show.mp3", cancel: {})
        })
        let task = FakeContinuedTask()
        job.continued = task

        work.continuedTaskExpired(job)

        #expect(task.completions == [false])
        #expect(job.continued == nil)
        #expect(cancelled)
        #expect(!work.isBusy)
        #expect(!resumed)

        // The job's own cleanup after cancellation must not complete the task again.
        work.end(job, success: false)
        #expect(task.completions == [false])

        #expect(work.resumeInterrupted() == ["Encoding show.mp3"])
        #expect(resumed)
        #expect(work.resumeInterrupted().isEmpty)
        for replacement in work.running { work.end(replacement) }
    }

    @Test func expiredJobWithoutRestartIsNotReportedAsPickedUp() {
        let work = BackgroundWork()
        var cancelled = false
        let job = work.begin("Exporting chapter clips", cancel: { cancelled = true })

        work.continuedTaskExpired(job)

        #expect(cancelled)
        #expect(!work.isBusy)
        #expect(work.resumeInterrupted().isEmpty)
    }

    @Test func failedRestartIsNotReportedAsPickedUp() {
        let work = BackgroundWork()
        var triedToRestart = false
        let job = work.begin("Exporting chapter clips", cancel: {}, resume: { triedToRestart = true })
        let otherJob = work.begin("Suggesting titles", cancel: {})
        defer { work.end(otherJob) }

        work.continuedTaskExpired(job)

        #expect(work.resumeInterrupted().isEmpty)
        #expect(triedToRestart)
        #expect(work.running.map(\.id) == [otherJob.id])
    }

    @Test func expiryAfterCompletionDoesNotQueueARestart() {
        let work = BackgroundWork()
        var cancelled = false
        let job = work.begin("Exporting chapter clips", cancel: { cancelled = true }, resume: {
            work.begin("Exporting chapter clips", cancel: {})
        })

        work.end(job)
        work.continuedTaskExpired(job)

        #expect(!cancelled)
        #expect(work.resumeInterrupted().isEmpty)
    }

    @Test func endCompletesContinuedTaskWithResult() {
        let work = BackgroundWork()
        let job = work.begin("Exporting chapter clips", cancel: {})
        let task = FakeContinuedTask()
        job.continued = task
        work.report(job, fraction: 0.5)
        #expect(task.progress.completedUnitCount == 500)

        work.end(job)

        #expect(task.completions == [true])
        #expect(job.continued == nil)
    }
}

/// The editor registers passes and export renders while they run to keep the iPad awake.
/// The tests use synthetic tones with review saving, transcription and playback disabled.
@MainActor
struct EditorBackgroundWorkTests {
    struct Boom: Error {}

    private func loaded(_ dir: URL, tracking: Bool = true) async throws -> (MultitrackEditorModel, BackgroundWork) {
        let rate = 8000.0
        let tone = (0..<Int(rate * 8)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / rate)) }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(tone, rate: rate, to: a)
        try AutoEditSession.writeWAV(tone, rate: rate, to: b)
        let model = MultitrackEditorModel()
        model.reviewsFolder = dir.appendingPathComponent("Reviews", isDirectory: true)
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        model.matchesTopicsAutomatically = false
        let work = BackgroundWork()
        model.backgroundWork = work
        if tracking { model.tracksBackgroundWork = true }
        model.importTracks([a, b], restore: false)
        for _ in 0..<400 where model.status != .ready { try await Task.sleep(nanoseconds: 50_000_000) }
        try #require(model.status == .ready)
        return (model, work)
    }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("editor-work-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func waitWhileBusy(_ model: MultitrackEditorModel) async throws {
        for _ in 0..<200 where model.isBusy { try await Task.sleep(nanoseconds: 50_000_000) }
    }

    @Test func aPassKeepsItsJobUntilItsResultIsApplied() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, work) = try await loaded(dir)
        var afterRan = false
        var jobEnded = false

        model.run("Slow pass…", actionName: "Slow Pass") { _, plan in
            try await Task.sleep(nanoseconds: 300_000_000)
            return plan
        } after: { _ in afterRan = true }
        #expect(model.isBusy)
        #expect(work.running.map { $0.name } == ["Slow pass…"])
        // Check the model when the job is removed.
        withObservationTracking {
            _ = work.running
        } onChange: {
            MainActor.assumeIsolated {
                jobEnded = true
                #expect(afterRan)
                #expect(model.status == .ready)
            }
        }

        try await waitWhileBusy(model)
        #expect(jobEnded)
        #expect(model.status == .ready)
        #expect(work.running.isEmpty)
    }

    @Test func aPassJobEndsWhenBackgroundTimeRunsOut() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, work) = try await loaded(dir)

        model.run("Slow pass…", actionName: "Slow Pass") { _, plan in
            try await Task.sleep(nanoseconds: 300_000_000)
            return plan
        }
        let job = try #require(work.running.first)

        work.continuedTaskExpired(job)

        #expect(work.running.isEmpty)
        #expect(work.resumeInterrupted().isEmpty)
        #expect(model.isBusy)   // the pass itself keeps running with the plan locked
        try await waitWhileBusy(model)
        #expect(model.status == .ready)
        #expect(model.lastAction?.hasPrefix("Slow Pass took") == true)
        #expect(work.running.isEmpty)
    }

    @Test func removeSilenceKeepsTheEditorAwakeAfterBackgroundTimeExpires() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, work) = try await loaded(dir)

        model.removeSilence()
        let job = try #require(work.running.first)
        // Expire before yielding the main actor so the pass cannot have applied its result yet.
        work.continuedTaskExpired(job)
        #expect(model.isBusy)
        #expect(work.isBusy)
        #expect(work.resumeInterrupted().isEmpty)
        #if os(iOS)
        #expect(job.backgroundTask == .invalid)
        #expect(UIApplication.shared.isIdleTimerDisabled)
        #endif

        // Finishing an unrelated job must still leave the pass protected.
        let other = work.begin("Keeping unsaved edits", cancel: {})
        work.end(other)
        #expect(work.isBusy)
        #if os(iOS)
        #expect(UIApplication.shared.isIdleTimerDisabled)
        #endif

        try await waitWhileBusy(model)
        #expect(model.status == .ready)
        #expect(model.lastAction?.hasPrefix("Remove Silence took") == true)
        #expect(!work.isBusy)
    }

    @Test func aFailingPassEndsItsJob() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, work) = try await loaded(dir)

        model.run("Failing pass…", actionName: "Failing Pass") { _, _ in
            try await Task.sleep(nanoseconds: 300_000_000)
            throw Boom()
        }
        #expect(work.running.count == 1)
        var failedFirst = false
        withObservationTracking {
            _ = work.running
        } onChange: {
            MainActor.assumeIsolated {
                if case .failed = model.status { failedFirst = true }
            }
        }

        try await waitWhileBusy(model)
        guard case .failed = model.status else {
            Issue.record("expected the pass to fail")
            return
        }
        #expect(work.running.isEmpty)
        #expect(failedFirst)
    }

    @Test func aPassDroppedByUndoEndsItsJob() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, work) = try await loaded(dir)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        var edited = try #require(model.plan)
        edited.silenceMutes = [Mute(track: 0, startFrame: 1000, endFrame: 4000, fadeFrames: 0, kind: "silence")]
        undo.beginUndoGrouping()
        model.editsChanged(edited, actionName: "Test Edit")
        undo.endUndoGrouping()

        model.run("Slow pass…", actionName: "Slow Pass") { _, plan in
            try await Task.sleep(nanoseconds: 300_000_000)
            return plan
        }
        #expect(work.running.count == 1)
        var droppedFirst = false
        withObservationTracking {
            _ = work.running
        } onChange: {
            MainActor.assumeIsolated {
                droppedFirst = model.lastAction == "Slow Pass canceled by Undo"
            }
        }
        undo.undo()

        try await waitWhileBusy(model)
        #expect(model.lastAction == "Slow Pass canceled by Undo")
        #expect(work.running.isEmpty)
        #expect(droppedFirst)
    }

    @Test func aMixKeepsItsJobThroughSidecarWrites() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, work) = try await loaded(dir)
        let word = TranscriptWord(text: "Hello.", start: 1, end: 1.5)
        model.useTranscriptForTesting(Transcript(engine: "test", locale: "en-US", tracks: [[word], []]))
        let mix = dir.appendingPathComponent("mix.wav")
        let chaptersURL = ChapterSidecar.url(forMix: mix)
        let transcriptURL = ChapterSidecar.transcriptURL(forMix: mix)
        var jobEnded = false
        var report: AutoEditSession.RenderReport?

        model.export(.mix(url: mix)) {
            #expect(jobEnded)
            report = $0
        }
        #expect(work.running.map { $0.name } == ["Rendering…"])
        // Check the files when the job is removed, before the export callback runs.
        withObservationTracking {
            _ = work.running
        } onChange: {
            MainActor.assumeIsolated {
                jobEnded = true
                #expect(model.status == .ready)
                #expect(FileManager.default.fileExists(atPath: chaptersURL.path))
                #expect(FileManager.default.fileExists(atPath: transcriptURL.path))
            }
        }

        for _ in 0..<400 where report == nil {
            if case .failed(let message) = model.status {
                Issue.record("export failed: \(message)")
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(report != nil)
        #expect(work.running.isEmpty)
    }

    @Test func onlyTheIPadRegistersPassesByDefault() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (model, work) = try await loaded(dir, tracking: false)
        #if os(iOS)
        let expected = ["Slow pass…"]
        #else
        let expected: [String] = []
        #endif

        model.run("Slow pass…", actionName: "Slow Pass") { _, plan in
            try await Task.sleep(nanoseconds: 300_000_000)
            return plan
        }
        #expect(work.running.map { $0.name } == expected)
        try await waitWhileBusy(model)
        #expect(model.status == .ready)
        #expect(work.running.isEmpty)
    }

    @Test func transcribingLabelNamesThisDevice() {
        #if os(iOS)
        #expect(MultitrackEditorModel.transcribingLabel == "Transcribing both tracks on this iPad (about a minute)…")
        #else
        #expect(MultitrackEditorModel.transcribingLabel == "Transcribing both tracks on this Mac (about a minute)…")
        #endif
    }
}
