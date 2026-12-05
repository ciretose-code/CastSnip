//
//  BackgroundWorkTests.swift
//  CastSnipTests
//
//  A stand-in continued-processing task records completion results.
//

import Foundation
import Testing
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
