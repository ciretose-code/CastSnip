//
//  BackgroundWork.swift
//  CastSnip
//
//  Long jobs the user starts (transcription, encoding, exporting clips) on iPad. While one
//  runs, the screen stays awake. If the user switches apps, iPadOS gives about 30 s of
//  background time, at roughly a third of the speed. Most jobs cancel on expiration and can
//  restart when the app returns. Editor work that can't be cancelled keeps the screen awake
//  until it finishes, even after giving up its background time.
//
//  Best effort on top: a job with progress also asks for a continued-processing task
//  (iPadOS 26), which can keep it going in the background with the system's progress UI. If
//  the system declines or ends it, the job falls back to resume-on-return.
//
//  On the Mac this is a no-op.
//

import Foundation
import Observation
#if os(iOS)
import UIKit
import BackgroundTasks
#endif

/// The parts of a continued-processing task that BackgroundWork uses.
protocol ContinuedTaskHandle: AnyObject {
    var progress: Progress { get }
    func setTaskCompleted(success: Bool)
}

#if os(iOS)
extension BGContinuedProcessingTask: ContinuedTaskHandle {}
#endif

@MainActor
@Observable
final class BackgroundWork {
    static let shared = BackgroundWork()

    final class Job: Identifiable {
        let id = UUID()
        let name: String
        let cancel: (() -> Void)?
        let resume: (() -> Void)?
        var fraction: Double = 0
        /// The system's continued-processing task, if it granted one. Kept until `end` completes it.
        var continued: ContinuedTaskHandle?
        #if os(iOS)
        var backgroundTask: UIBackgroundTaskIdentifier = .invalid
        #endif

        init(name: String, cancel: (() -> Void)?, resume: (() -> Void)?) {
            self.name = name
            self.cancel = cancel
            self.resume = resume
        }
    }

    private(set) var running: [Job] = []
    /// Jobs whose background assertion ended while the original work is still in progress.
    private var awaitingCompletion: Set<UUID> = []
    private var toResume: [(name: String, start: () -> Void)] = []
    /// Shown while work runs and the app is in the background or comes back.
    static let slowerNote = "Work continues for a short while in the background, more slowly. Keep CastSnip open to finish sooner."

    var isBusy: Bool { !running.isEmpty || !awaitingCompletion.isEmpty }

    /// Starts tracking a job. `cancel` stops it; `resume` (if given) starts and registers a
    /// replacement synchronously when the app returns. Call `end` when the job finishes or fails.
    @discardableResult
    func begin(_ name: String, continued: Bool = false, cancel: @escaping () -> Void, resume: (() -> Void)? = nil) -> Job {
        start(Job(name: name, cancel: cancel, resume: resume), continued: continued)
    }

    /// The caller keeps working after expiration and calls `end` on actual completion.
    func beginUncancellable(_ name: String) -> Job {
        start(Job(name: name, cancel: nil, resume: nil), continued: false)
    }

    private func start(_ job: Job, continued: Bool) -> Job {
        running.append(job)
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = true
        job.backgroundTask = UIApplication.shared.beginBackgroundTask(withName: job.name) { [weak self, weak job] in
            MainActor.assumeIsolated {
                guard let self, let job else { return }
                self.expire(job)
            }
        }
        if continued { requestContinuedProcessing(for: job) }
        #endif
        return job
    }

    /// Progress (0…1) for the system's progress UI when the job runs as a continued task.
    func report(_ job: Job, fraction: Double) {
        job.fraction = fraction
        if let c = job.continued {
            c.progress.totalUnitCount = 1000
            c.progress.completedUnitCount = Int64(max(0, min(1, fraction)) * 1000)
        }
    }

    func end(_ job: Job, success: Bool = true) {
        if let i = running.firstIndex(where: { $0 === job }) {
            running.remove(at: i)
            releaseBackgroundTime(for: job, success: success)
        } else if awaitingCompletion.remove(job.id) == nil {
            return
        }
        #if os(iOS)
        if !isBusy { UIApplication.shared.isIdleTimerDisabled = false }
        #endif
    }

    private func releaseBackgroundTime(for job: Job, success: Bool) {
        job.continued?.setTaskCompleted(success: success)
        job.continued = nil
        #if os(iOS)
        if job.backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(job.backgroundTask)
            job.backgroundTask = .invalid
        }
        #endif
    }

    private func expire(_ job: Job) {
        guard let i = running.firstIndex(where: { $0 === job }) else { return }
        guard let cancel = job.cancel else {
            awaitingCompletion.insert(job.id)
            running.remove(at: i)
            releaseBackgroundTime(for: job, success: false)
            return
        }
        cancel()
        if let resume = job.resume {
            toResume.append((job.name, resume))
        }
        end(job, success: false)
    }

    /// Keep the handle attached during expiration so `end` can complete the system task.
    func continuedTaskExpired(_ job: Job) {
        expire(job)
    }

    /// Runs queued restarts and returns the names of jobs that started a replacement.
    func resumeInterrupted() -> [String] {
        let jobs = toResume
        toResume = []
        return jobs.compactMap { job in
            let runningIDs = Set(running.map(\.id))
            job.start()
            return running.contains { !runningIDs.contains($0.id) } ? job.name : nil
        }
    }

    #if os(iOS)
    /// Best effort: a continued-processing task keeps the job running with system progress UI.
    private func requestContinuedProcessing(for job: Job) {
        guard let bundle = Bundle.main.bundleIdentifier else { return }
        let id = "\(bundle).job.\(job.id.uuidString)"
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { [weak self, weak job] task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask, let self, let job,
                      self.running.contains(where: { $0 === job }) else {
                    task.setTaskCompleted(success: false)
                    return
                }
                job.continued = task
                self.report(job, fraction: job.fraction)
                task.expirationHandler = { [weak self, weak job] in
                    Task { @MainActor in
                        guard let self, let job else { return }
                        self.continuedTaskExpired(job)
                    }
                }
            }
        }
        guard registered else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: "CastSnip", subtitle: job.name)
        request.strategy = .fail   // only while the user is here to start it; never queued for later
        try? BGTaskScheduler.shared.submit(request)
    }
    #endif
}
