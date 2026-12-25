import Foundation

/// A look-ahead peak limiter for a stream of mono blocks. The gain ramps down before a sample
/// that is over the ceiling, holds after it and then recovers. All other samples pass through
/// unchanged, except that a sample that is not finite becomes 0.
/// `limit` allocates nothing, so it can run on the audio thread. Peaks are sample peaks.
/// Each limiter uniquely owns its history to avoid copy-on-write allocations.
public struct PeakLimiter: ~Copyable, Sendable {
    public let ceiling: Float
    /// Frames `limit` reads after the ones it writes.
    public let lookahead: Int
    /// At most this many preceding frames can affect the current reduction.
    let historyFrames: Int
    private let holdFrames: Int
    private let attackStep: Float, releaseStep: Float
    /// Gain reduction at the last written frame (0 = none).
    private var reduction: Float = 0
    /// The reductions asked for in the current run of `recent.count` frames, up to `phase`. From
    /// `phase` on, each entry is the highest one from there to the end of the previous run.
    private var recent: [Float]
    private var phase = 0
    /// Highest reduction asked for in the current run.
    private var newest: Float = 0

    public init(sampleRate: Double, ceiling: Float = 1) {
        // Steps are multiples of 2^-24, like every reduction below, so the ramps never round
        // and the result does not depend on the block size.
        func step(_ frames: Int) -> Float { (Float(1 << 24) / Float(frames)).rounded(.up) / Float(1 << 24) }
        self.ceiling = ceiling
        let attackFrames = max(1, Int((0.005 * sampleRate).rounded()))
        holdFrames = attackFrames + 1
        lookahead = attackFrames + holdFrames - 1
        // Half a cycle at 20 Hz: the gain stays put from one crest of a low wave to the next.
        let sustainFrames = max(1, Int((0.025 * sampleRate).rounded()))
        let releaseFrames = max(1, Int((0.2 * sampleRate).rounded()))
        historyFrames = sustainFrames + releaseFrames
        recent = [Float](repeating: 0, count: sustainFrames + 1)
        attackStep = step(attackFrames)
        releaseStep = step(releaseFrames)
    }

    /// Forget the gain reduction before the next block.
    public mutating func reset() {
        reduction = 0
        phase = 0
        newest = 0
        for i in recent.indices { recent[i] = 0 }
    }

    /// Limits the first `count` frames of `x` in place. The rest of `x` is the look-ahead:
    /// pass `lookahead` frames, or fewer at the end of the audio. `scratch` is at least as long as `x`.
    public mutating func limit(_ x: UnsafeMutableBufferPointer<Float>, count: Int,
                               scratch: UnsafeMutableBufferPointer<Float>) {
        precondition(count <= x.count && scratch.count >= x.count)
        for i in 0..<x.count where !x[i].isFinite { x[i] = 0 }
        // Take the peak in each forward hold window. Each window spans at most two
        // blocks: a suffix of this block and a prefix of the next. This gives a
        // sliding maximum in linear time, using only the caller's scratch buffer.
        for start in stride(from: 0, to: x.count, by: holdFrames) {
            let end = min(start + holdFrames, x.count)
            var peak: Float = 0
            for i in (start..<end).reversed() {
                peak = max(peak, abs(x[i]))
                scratch[i] = peak
            }
            peak = 0
            for i in start..<end {
                let next = i + holdFrames - 1
                if i > start, next < x.count { peak = max(peak, abs(x[next])) }
                scratch[i] = max(scratch[i], peak)
            }
        }
        // Ramp down to the held peak before it arrives, so rising samples near
        // the crest share a gain instead of each being reduced to the ceiling.
        var held: Float = 0
        for i in (0..<x.count).reversed() {
            let level = scratch[i]
            held = max(held - attackStep, level > ceiling ? 1 - ceiling / level : 0)
            scratch[i] = held
        }
        // Hold the highest reduction of the last recent.count frames, so a falling wave keeps
        // the gain of its crest, then recover from the actual gain reduction, including the
        // attack. Only written frames advance the hold and release state.
        held = reduction
        for i in 0..<count {
            recent[phase] = scratch[i]
            newest = max(newest, scratch[i])
            phase += 1
            var sustained = newest
            if phase < recent.count {
                sustained = max(sustained, recent[phase])
            } else {
                for j in (0..<(recent.count - 1)).reversed() { recent[j] = max(recent[j], recent[j + 1]) }
                phase = 0
                newest = 0
            }
            held = max(held - releaseStep, sustained)
            if held > 0 { x[i] = min(ceiling, max(-ceiling, x[i] * (1 - held))) }
        }
        reduction = held
    }
}
