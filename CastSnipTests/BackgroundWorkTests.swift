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
        let job = work.begin("Encoding show.mp3", cancel: { cancelled = true }, resume: { resumed = true })
        let task = FakeContinuedTask()
        job.continued = task

        work.continuedTaskExpired(job)

        #expect(task.completions == [false])
        #expect(job.continued == nil)
        #expect(cancelled)
        #expect(!work.isBusy)
        #expect(work.interrupted == ["Encoding show.mp3"])

        // The job's own cleanup after cancellation must not complete the task again.
        work.end(job, success: false)
        #expect(task.completions == [false])

        work.resumeInterrupted()
        #expect(resumed)
    }

    @Test func expiredJobWithoutRestartIsNotReportedAsPickedUp() {
        let work = BackgroundWork()
        var cancelled = false
        let job = work.begin("Exporting chapter clips", cancel: { cancelled = true })

        work.continuedTaskExpired(job)

        #expect(cancelled)
        #expect(!work.isBusy)
        #expect(work.interrupted.isEmpty, "nothing restarts, so nothing is reported as picked up")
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
