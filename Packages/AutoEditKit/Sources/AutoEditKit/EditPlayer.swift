import AVFoundation
import Foundation
import os

/// Real-time playback of an edit plan, straight from the decoded sources. It walks the
/// output timeline: cuts are skipped (with the renderer's seam fades), inserted gaps
/// play silence, mutes apply per track, and moved clips play at their destination.
/// The reported position is in source frames (inside a gap: where it was inserted),
/// so the editor can draw it on either timeline. Matches the offline render.
public final class EditPlayer: @unchecked Sendable {
    struct Clip { var track: Int; var dest: Int64; var src: Int64; var move: Move }
    struct Snapshot {
        var segments: [Segment] = []
        var mutes: [[Mute]] = [[], []]          // per track, sorted by start
        var maxEnd: [[Int64]] = [[], []]        // prefix max of end, for overlap scans
        var clips: [Clip] = []
        var seam: Int64 = 0
        var total: Int64 = 0
        var outputTotal: Int64 = 0
        var level: [Float] = [1, 1]
        var mixScale: Float = 0.5
        var shifts: [Int64] = [0, 0]
        var plan: EditPlan?
    }

    private let session: AutoEditSession
    /// The decoded tracks, taken once here so the audio callback allocates nothing.
    private let sourceA: [Float], sourceB: [Float]
    private let engine = AVAudioEngine()
    private let timePitch = AVAudioUnitTimePitch()
    private var node: AVAudioSourceNode!
    private let lock = OSAllocatedUnfairLock()
    private var snapshot = Snapshot()
    private var cursor: Int64 = 0          // output frame (edited) or source frame (original)
    private var segIndex = 0
    private var stopAt: Int64? = nil        // same units as cursor
    private var playing = false
    private var bypass = false
    private var gains: [Float] = [1, 1]
    private var limiter: PeakLimiter
    private var limiterNeedsHistory = true
    /// Frames mixed and limited at a time, and buffers that also fit the priming window.
    private static let block = 1024
    private var mixed: [Float], scratch: [Float]
    private var planUpdateObserver: (@Sendable (EditPlan) -> Void)?
    private var playbackRequestObserver: (@Sendable (PlaybackRequest) -> Void)?
    #if os(iOS)
    private var observers: [NSObjectProtocol] = []
    private var resumeAfterInterruption = false
    #endif

    /// Called (on the notification's thread) when playback stops or resumes on its own:
    /// an audio interruption such as a phone call, or headphones unplugged. The argument is
    /// `isPlaying`. iOS only; never called on the Mac.
    public var playbackChanged: (@Sendable (Bool) -> Void)?

    public init(session: AutoEditSession) throws {
        self.session = session
        sourceA = session.audio.first?.samples ?? []
        sourceB = session.audio.count > 1 ? session.audio[1].samples : []
        limiter = PeakLimiter(sampleRate: session.sampleRate)
        mixed = [Float](repeating: 0, count: max(Self.block, limiter.historyFrames) + limiter.lookahead)
        scratch = [Float](repeating: 0, count: mixed.count)
        let format = AVAudioFormat(standardFormatWithSampleRate: session.sampleRate, channels: 2)!
        node = AVAudioSourceNode(format: format) { [unowned self] _, _, frameCount, buffers in
            self.render(Int(frameCount), UnsafeMutableAudioBufferListPointer(buffers))
            return noErr
        }
        engine.attach(node)
        engine.attach(timePitch)
        engine.connect(node, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        #if os(iOS)
        try configureAudioSession()
        #endif
        engine.prepare()
    }

    deinit {
        #if os(iOS)
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        #endif
        engine.stop()
    }

    #if os(iOS)
    // MARK: iOS audio session

    /// `.playback` (plays with the silent switch on, and in the background when the app has
    /// the audio background mode). The source node runs at the tracks' rate; the main mixer
    /// converts to the hardware rate (44.1 or 48 kHz, whatever the route uses).
    private func configureAudioSession() throws {
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playback, mode: .default)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: audioSession,
                                            queue: nil) { [weak self] note in self?.handleInterruption(note) })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: audioSession,
                                            queue: nil) { [weak self] note in self?.handleRouteChange(note) })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                            queue: nil) { [weak self] _ in self?.handleConfigurationChange() })
    }

    /// A call or another app's audio stopped us: pause, and resume afterwards only when the
    /// system says so (and we were playing).
    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            let was = lock.withLock { let p = playing; playing = false; return p }
            resumeAfterInterruption = was
            if was { playbackChanged?(false) }
        case .ended:
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
                .map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            let resume = resumeAfterInterruption && options.contains(.shouldResume)
            resumeAfterInterruption = false
            guard resume else { return }
            do {
                try startEngine()
                lock.withLock { playing = true }
                playbackChanged?(true)
            } catch {
                playbackChanged?(false)
            }
        @unknown default:
            break
        }
    }

    /// Headphones unplugged (or the output went away): pause, as the system's players do.
    private func handleRouteChange(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        let was = lock.withLock { let p = playing; playing = false; return p }
        if was { playbackChanged?(false) }
    }

    /// The engine stops when the hardware format changes (new route or sample rate);
    /// restart it if we were playing. The main mixer converts to the new output rate.
    private func handleConfigurationChange() {
        guard isPlaying, !engine.isRunning else { return }
        do { try engine.start() } catch {
            lock.withLock { playing = false }
            playbackChanged?(false)
        }
    }
    #endif

    private func startEngine() throws {
        #if os(iOS)
        try AVAudioSession.sharedInstance().setActive(true)
        #endif
        if !engine.isRunning { try engine.start() }
    }

    /// Install a new plan (cheap; safe while playing). Playback keeps its source position.
    public func update(_ plan: EditPlan) {
        var s = Snapshot()
        for t in 0..<2 {
            let m = plan.mutes.filter { $0.track == t }.sorted { $0.startFrame < $1.startFrame }
            var running: Int64 = .min
            s.mutes[t] = m
            s.maxEnd[t] = m.map { running = max(running, $0.endFrame); return running }
        }
        s.segments = plan.segments
        s.clips = plan.moves.map { Clip(track: $0.track, dest: plan.destination($0), src: $0.startFrame, move: $0) }
        s.seam = Int64((plan.settings.seamFadeSeconds * plan.sampleRate).rounded())
        s.total = plan.totalFrames
        s.outputTotal = plan.outputFrames
        s.level = plan.trackGains
        s.mixScale = plan.settings.levelTracks ? 1 : 0.5
        s.shifts = (0..<2).map { plan.shiftFrames($0) }
        s.plan = plan
        let installed = s
        let observer = lock.withLock {
            let source = sourcePosition()
            snapshot = installed
            if !bypass { cursor = installed.plan?.outputFrame(ofSource: source) ?? 0; segIndex = 0 }
            limiterNeedsHistory = true
            return planUpdateObserver
        }
        observer?(plan)
    }

    /// Observe plans after they are installed, without starting playback.
    @_spi(Testing) public func setPlanUpdateObserver(_ observer: (@Sendable (EditPlan) -> Void)?) {
        lock.withLock { planUpdateObserver = observer }
    }

    @_spi(Testing) public struct PlaybackRequest: Sendable {
        /// Output frames for edited playback, source frames for original playback.
        public let startFrame: Int64
        public let endFrame: Int64?
        public let original: Bool
        public let plan: EditPlan?
    }

    /// Observe the scheduled playback window and plan in place of starting the audio engine.
    @_spi(Testing) public func setPlaybackRequestObserver(_ observer: (@Sendable (PlaybackRequest) -> Void)?) {
        lock.withLock { playbackRequestObserver = observer }
    }

    /// Source-frame position (for the editor's playhead).
    public var position: Int64 { lock.withLock { sourcePosition() } }
    /// Output (edited-timeline) position, nil when playing the original. Unlike `position`
    /// it keeps moving through inserted gaps (where moved clips play).
    public var outputPosition: Int64? { lock.withLock { bypass ? nil : cursor } }
    public var isPlaying: Bool { lock.withLock { playing } }

    private func sourcePosition() -> Int64 {
        if bypass { return cursor }
        return snapshot.plan?.sourceFrame(ofOutput: cursor) ?? cursor
    }

    /// Playback speed (0.5...2), pitch preserved.
    public var rate: Float {
        get { timePitch.rate }
        set { timePitch.rate = min(2, max(0.5, newValue)) }
    }

    /// Per-track solo/mute: gains[0] for A, gains[1] for B.
    public func setTrackGains(_ g: [Float]) {
        lock.withLock {
            guard gains != g else { return }
            gains = g
            limiterNeedsHistory = true
        }
    }

    /// Change the per-track linear levels (leveling plus the user's offset) at the current
    /// position in the loaded plan or preview.
    public func setLevels(_ level: [Float]) {
        guard level.count == 2 else { return }
        lock.withLock {
            guard snapshot.level != level else { return }
            snapshot.level = level
            limiterNeedsHistory = true
        }
    }

    /// Play from a source frame; optionally stop at source frame `until`. `original` ignores all edits.
    public func play(from frame: Int64, until: Int64? = nil, original: Bool = false) throws {
        try startPlayback {
            bypass = original
            let plan = snapshot.plan
            cursor = original ? max(0, frame) : (plan?.outputFrame(ofSource: max(0, frame)) ?? 0)
            stopAt = until.map { original ? $0 : (plan?.outputFrame(ofSource: $0) ?? $0) }
        }
    }

    /// Play from an output (edited-timeline) frame, e.g. inside an inserted gap.
    public func play(fromOutput o: Int64, untilOutput: Int64? = nil) throws {
        try startPlayback {
            bypass = false
            cursor = max(0, o)
            stopAt = untilOutput
        }
    }

    private func startPlayback(configure: @Sendable () -> Void) throws {
        let observed = lock.withLock {
            configure()
            segIndex = 0
            limiterNeedsHistory = true
            playing = true
            return playbackRequestObserver.map { observer in
                (observer, PlaybackRequest(startFrame: cursor, endFrame: stopAt, original: bypass, plan: snapshot.plan))
            }
        }
        if let observed {
            observed.0(observed.1)
        } else {
            try startEngine()
        }
    }

    public func pause() { lock.withLock { playing = false } }

    public func seek(to frame: Int64) {
        lock.withLock {
            cursor = bypass ? max(0, frame) : (snapshot.plan?.outputFrame(ofSource: max(0, frame)) ?? 0)
            segIndex = 0
            limiterNeedsHistory = true
        }
    }

    /// Pull `frames` from the start without an audio device. `original` renders as Play Original.
    func renderForTesting(frames: Int, original: Bool = false) -> [Float] {
        lock.withLock { cursor = 0; stopAt = nil; bypass = original; segIndex = 0; limiterNeedsHistory = true; playing = true }
        return renderCurrentForTesting(frames: frames)
    }

    /// Pull frames from the current playback position without restarting.
    func renderCurrentForTesting(frames: Int) -> [Float] {
        var out = [Float](repeating: 0, count: frames)
        var l = [Float](repeating: 0, count: 512), r = [Float](repeating: 0, count: 512)
        var done = 0
        while done < frames {
            let n = min(512, frames - done)
            l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in
                let abl = AudioBufferList.allocate(maximumBuffers: 2)
                abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: lp.baseAddress)
                abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: rp.baseAddress)
                render(n, abl)
                free(abl.unsafeMutablePointer)
            } }
            for i in 0..<n { out[done + i] = l[i] }
            done += n
        }
        return out
    }

    // MARK: Audio thread

    private func render(_ n: Int, _ abl: UnsafeMutableAudioBufferListPointer) {
        lock.lock()
        defer { lock.unlock() }
        let left = abl[0].mData!.assumingMemoryBound(to: Float.self)
        let right = abl.count > 1 ? abl[1].mData!.assumingMemoryBound(to: Float.self) : left
        guard playing else {
            for i in 0..<n { left[i] = 0; right[i] = 0 }
            return
        }
        let s = snapshot
        let end = bypass ? s.total : s.outputTotal
        mixed.withUnsafeMutableBufferPointer { mixed in scratch.withUnsafeMutableBufferPointer { scratch in
            if limiterNeedsHistory {
                primeLimiter(s, end: end, mixed: mixed, scratch: scratch)
                limiterNeedsHistory = false
            }
            var done = 0
            while done < n {
                let count = min(n - done, Self.block)
                let x = UnsafeMutableBufferPointer(rebasing: mixed[0..<(count + limiter.lookahead)])
                fillMix(s, from: cursor, end: end, into: x)
                limiter.limit(x, count: count, scratch: scratch)
                for i in 0..<count {
                    if let stop = stopAt, cursor >= stop { playing = false }
                    if !playing || cursor >= end {
                        playing = false
                        left[done + i] = 0; right[done + i] = 0
                        continue
                    }
                    left[done + i] = x[i]; right[done + i] = x[i]
                    cursor += 1
                }
                done += count
            }
        } }
    }

    /// Rebuild the release state from the current mix on the audio thread. Reduction
    /// cannot survive a full release interval, so no earlier audio needs to be mixed.
    private func primeLimiter(_ s: Snapshot, end: Int64, mixed: UnsafeMutableBufferPointer<Float>,
                              scratch: UnsafeMutableBufferPointer<Float>) {
        limiter.reset()
        let target = min(cursor, end)
        let count = Int(min(target, Int64(limiter.historyFrames)))
        guard count > 0 else { return }
        let x = UnsafeMutableBufferPointer(rebasing: mixed[0..<(count + limiter.lookahead)])
        fillMix(s, from: target - Int64(count), end: end, into: x)
        limiter.limit(x, count: count, scratch: scratch)
    }

    /// The mix before limiting, from the given frame on (0 past the end).
    /// Reading history and look-ahead does not move the playing position.
    private func fillMix(_ s: Snapshot, from frame: Int64, end: Int64, into out: UnsafeMutableBufferPointer<Float>) {
        let srcA = sourceA, srcB = sourceB   // no allocation (the array literal here used to allocate)
        var cursor = frame, segIndex = self.segIndex
        // A seek or overlapping look-ahead can start outside the cached segment.
        if !bypass, cursor < end,
           segIndex >= s.segments.count || cursor < s.segments[segIndex].outputStart || cursor >= s.segments[segIndex].outputEnd {
            var lo = 0, hi = s.segments.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if s.segments[mid].outputEnd <= cursor { lo = mid + 1 } else { hi = mid }
            }
            segIndex = lo
        }
        for i in 0..<out.count {
            guard cursor < end else { out[i] = 0; continue }
            var v: Float = 0
            if bypass {
                let fa = Int(cursor) - Int(s.shifts[0])
                let fb = Int(cursor) - Int(s.shifts[1])
                let va: Float = (fa >= 0 && fa < srcA.count) ? srcA[fa] : 0
                let vb: Float = (fb >= 0 && fb < srcB.count) ? srcB[fb] : 0
                v = s.mixScale * (va * gains[0] * s.level[0] + vb * gains[1] * s.level[1])
            } else {
                while segIndex < s.segments.count && s.segments[segIndex].outputEnd <= cursor { segIndex += 1 }
                if segIndex < s.segments.count, !s.segments[segIndex].isGap {
                    let seg = s.segments[segIndex]
                    let fr = seg.sourceStart + (cursor - seg.outputStart)
                    var edge: Float = 1
                    let seam = min(s.seam, seg.sourceEnd - seg.sourceStart)
                    if seam > 0 {
                        if seg.sourceStart > 0 { edge = min(edge, Float(fr - seg.sourceStart) / Float(seam)) }
                        if seg.sourceEnd < s.total { edge = min(edge, Float(seg.sourceEnd - 1 - fr) / Float(seam)) }
                    }
                    let fa = Int(fr) - Int(s.shifts[0])
                    let fb = Int(fr) - Int(s.shifts[1])
                    var va: Float = (fa >= 0 && fa < srcA.count) ? srcA[fa] : 0
                    var vb: Float = (fb >= 0 && fb < srcB.count) ? srcB[fb] : 0
                    va *= muteGain(s.mutes[0], s.maxEnd[0], fr) * edge * s.level[0]
                    vb *= muteGain(s.mutes[1], s.maxEnd[1], fr) * edge * s.level[1]
                    v = s.mixScale * (va * gains[0] + vb * gains[1])
                }
                for c in s.clips where cursor >= c.dest && cursor < c.dest + c.move.lengthFrames {
                    let k = cursor - c.dest
                    let f = Int(c.src + k) - Int(s.shifts[c.track])
                    let x = c.track == 0 ? srcA : srcB
                    if f >= 0 && f < x.count {
                        v += s.mixScale * x[f] * c.move.envelope(k) * s.level[c.track] * gains[c.track]
                    }
                }
            }
            out[i] = v
            cursor += 1
        }
        self.segIndex = segIndex
    }

    @inline(__always) private func muteGain(_ mutes: [Mute], _ maxEnd: [Int64], _ f: Int64) -> Float {
        var lo = 0, hi = mutes.count
        while lo < hi { let m = (lo + hi) / 2; if mutes[m].startFrame <= f { lo = m + 1 } else { hi = m } }
        var j = lo - 1
        var g: Float = 1
        while j >= 0 && maxEnd[j] > f {
            g = min(g, mutes[j].gain(f))
            j -= 1
        }
        return g
    }
}
