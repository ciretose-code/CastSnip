import Accelerate
import Foundation

#if arch(x86_64)
/// Float16 does not exist on Intel Macs. The app is arm64-only; this keeps the unused Intel slice compiling.
public typealias MelSample = Float
#else
public typealias MelSample = Float16
#endif

/// 64-bin log-mel at 100 fps on 16 kHz mono, reproducing `filler_model/features.py`:
/// 400-sample periodic-Hann windows, 160 hop, 512-point FFT, squared unscaled DFT,
/// HTK mel bank 0-8000 Hz, 10*log10(max(power, 1e-10)); final windows zero-padded.
/// Values are rounded through Float16 like the stored training features.
public struct FillerFeatures: Sendable {
    public static let rate = 16000.0, hop = 160, window = 400, fft = 512, bins = 64
    public let frames: Int
    /// frames x 64, row-major, as stored: every value is already rounded through Float16,
    /// so keeping Float16 is lossless and halves the memory.
    public let mel16: [MelSample]
    /// frames x 64, row-major, as Float (a converted copy of `mel16`; exact).
    public var mel: [Float] { mel16.map { Float($0) } }
    /// per-frame 10*log10(max(mean(x^2), 1e-12))
    public var energy: [Float]

    /// Features of a whole 16 kHz track (the reference; `extract` streams the same thing).
    public static func compute(_ audio16k: MonoAudio) -> FillerFeatures {
        precondition(audio16k.sampleRate == rate)
        var f = Featurizer(expectedSamples: audio16k.samples.count)
        audio16k.samples.withUnsafeBufferPointer { f.append($0) }
        return f.finish()
    }

    /// Resamples `audio` to 16 kHz and featurizes it block by block, without holding the
    /// resampled track: same converter, same blocks, same frames as
    /// `compute(AudioIO.resample(audio, to: rate))`, bit for bit.
    /// `progress` gets 0...1, once per block.
    public static func extract(_ audio: MonoAudio, cancel: () throws -> Void = {},
                               progress: (Double) -> Void = { _ in }) throws -> FillerFeatures {
        let expected = Int(Double(audio.samples.count) * rate / audio.sampleRate) + 1024
        var f = Featurizer(expectedSamples: expected)
        try AudioIO.resample(audio, to: rate, cancel: cancel, progress: progress) { f.append($0) }
        return f.finish()
    }

    /// Incremental featurizer: feed 16 kHz samples in any block sizes, then `finish`.
    /// Emits each frame as soon as its 400-sample window is complete; the last frames are
    /// zero-padded at `finish`, exactly like a whole-track pass.
    public struct Featurizer {
        private let kernel = Kernel()
        private var pending: [Float] = []     // samples from frame `next`'s start onward
        private var next = 0                  // next frame to emit
        private var received = 0              // samples appended so far
        private var mel16: [MelSample] = []
        private var energy: [Float] = []

        public init(expectedSamples: Int = 0) {
            let frames = expectedSamples > 0 ? (expectedSamples - 1) / hop + 1 : 0
            mel16.reserveCapacity(frames * bins)
            energy.reserveCapacity(frames)
            pending.reserveCapacity(1 << 17)
        }

        public mutating func append(_ block: UnsafeBufferPointer<Float>) {
            pending.append(contentsOf: block)
            received += block.count
            var used = 0
            while used + window <= pending.count {   // frame `next` has its full window
                emit(from: used, count: window)
                used += hop
            }
            pending.removeFirst(used)
        }

        public mutating func finish() -> FillerFeatures {
            let n = received == 0 ? 0 : (received - 1) / hop + 1
            var used = 0
            while next < n {   // final windows: fewer than 400 samples, zero-padded
                emit(from: used, count: min(window, pending.count - used))
                used += hop
            }
            return FillerFeatures(frames: n, mel16: mel16, energy: energy)
        }

        private mutating func emit(from start: Int, count: Int) {
            let e = pending.withUnsafeBufferPointer { kernel.frame($0.baseAddress! + start, count: count, into: &mel16) }
            energy.append(e)
            next += 1
        }
    }

    /// One frame's features (the arithmetic of `filler_model/features.py`).
    final class Kernel {
        let bank = melBank()
        var taper = [Float](repeating: 0, count: window)
        let log2n = vDSP_Length(9)
        let setup: FFTSetup
        var windowed = [Float](repeating: 0, count: fft)
        var real = [Float](repeating: 0, count: fft / 2), imag = [Float](repeating: 0, count: fft / 2)
        var power = [Float](repeating: 0, count: fft / 2 + 1)

        init() {
            for i in 0..<window { taper[i] = Float(0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(window))) }
            setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        }
        deinit { vDSP_destroy_fftsetup(setup) }

        /// `x[0..<count]` (count <= 400; the rest of the window is zero). Appends 64 mel
        /// values to `mel` and returns the frame's energy.
        func frame(_ x: UnsafePointer<Float>, count: Int, into mel: inout [MelSample]) -> Float {
            for i in 0..<fft { windowed[i] = 0 }
            var e = 0.0
            for i in 0..<count {
                let v = x[i]
                e += Double(v) * Double(v)
                windowed[i] = v * taper[i]
            }
            let energy = Float(MelSample(Float(10 * log10(max(e / Double(window), 1e-12)))))
            // packed real FFT: vDSP scales by 2 relative to the unscaled DFT
            real.withUnsafeMutableBufferPointer { rp in
                imag.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    windowed.withUnsafeBufferPointer { fp in
                        fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fft / 2) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(fft / 2))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    power[0] = (rp[0] / 2) * (rp[0] / 2)
                    power[fft / 2] = (ip[0] / 2) * (ip[0] / 2)
                    for k in 1..<(fft / 2) {
                        let re = rp[k] / 2, im = ip[k] / 2
                        power[k] = re * re + im * im
                    }
                }
            }
            for b in 0..<bins {
                var s: Float = 0
                let row = bank[b]
                for k in row.first..<(row.first + row.weights.count) { s += power[k] * row.weights[k - row.first] }
                mel.append(MelSample(10 * log10(max(s, 1e-10))))
            }
            return energy
        }
    }

    struct Band { let first: Int; let weights: [Float] }

    static func melBank() -> [Band] {
        let freqs = (0...(fft / 2)).map { Double($0) * rate / Double(fft) }
        let top = 2595 * log10(1 + 8000.0 / 700)
        let edges = (0..<(bins + 2)).map { 700 * (pow(10, (Double($0) * top / Double(bins + 1)) / 2595) - 1) }
        return (0..<bins).map { b in
            let lo = edges[b], mid = edges[b + 1], hi = edges[b + 2]
            let w = freqs.map { hz in Float(max(0, min((hz - lo) / (mid - lo), (hi - hz) / (hi - mid)))) }
            let first = w.firstIndex(where: { $0 > 0 }) ?? 0
            let last = w.lastIndex(where: { $0 > 0 }) ?? 0
            return Band(first: first, weights: Array(w[first...last]))
        }
    }
}
