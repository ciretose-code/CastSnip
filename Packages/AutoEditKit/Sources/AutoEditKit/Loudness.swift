import Accelerate
import AVFoundation
import Darwin
import Foundation

/// Integrated loudness (ITU-R BS.1770, gated) and true peak of a whole file.
public struct Loudness: Equatable, Sendable {
    /// LUFS. Nil when no block passes the gate: silence, or less than 0.4 s of audio.
    public var integrated: Double?
    /// dBTP, from at least 8x oversampling.
    public var truePeak: Double

    public init(integrated: Double?, truePeak: Double) {
        self.integrated = integrated
        self.truePeak = truePeak
    }

    /// Measures `url` as `channels` channels (1 = downmix, 2 = a mono file counts twice), or
    /// as the file's own. Only the first two channels count, as in the MP3 encode.
    /// Stops with `CancellationError` when the calling task is cancelled; `progress` gets 0...1.
    public static func measure(_ url: URL, channels: Int? = nil,
                               progress: (Double) -> Void = { _ in }) throws -> Loudness {
        let meter = try readMeter(url, channels: channels, progress: progress)
        return Loudness(integrated: meter.integrated(), truePeak: meter.truePeak)
    }

    private static func readMeter(_ url: URL, channels: Int? = nil,
                                  progress: (Double) -> Void) throws -> LoudnessMeter {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let channels = channels ?? min(2, Int(format.channelCount))
        guard (1...2).contains(channels), format.channelCount > 0 else {
            throw AudioError.conversion("channels")
        }
        var meter = LoudnessMeter(sampleRate: format.sampleRate, channels: channels)
        try eachBlock(of: file, channels: channels, after: TruePeak.after, progress: progress) { planes, count in
            meter.add(planes, count: count)
        }
        return meter
    }

    /// Writes `url` to `output` as 32-bit float with its loudness moved to `target` LUFS and
    /// its true peak held at `ceiling` dBTP. The ceiling wins when both cannot be met.
    /// Returns false, and writes nothing, when loudness is unavailable and the peak is at or below the ceiling.
    /// Throws, and leaves the file alone, when `output` is `url` itself, also through a link or an alias.
    public static func normalize(_ url: URL, to output: URL, channels: Int, target: Double, ceiling: Double = -1,
                                 progress: (Double) -> Void = { _ in }) throws -> Bool {
        guard !isSameFile(url, output) else { throw AudioError.conversion("the output is the source file") }
        var sourceIdentity = stat()
        guard stat(resolvedFile(url).path, &sourceIdentity) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let directory = output.deletingLastPathComponent().resolvingSymlinksInPath()
        let source = try readMeter(url, channels: channels, progress: { progress($0 / 2) })
        guard source.integrated() != nil || source.truePeak > ceiling else {
            progress(1)
            return false
        }
        // Gain can move blocks across the absolute gate, which changes the loudness by more or
        // less than the gain. Gate the scaled energies again until the gain settles.
        var gainDB = 0.0
        for _ in 0..<8 {
            let gain = Float(pow(10, gainDB / 20))
            guard let loudness = source.integrated(gainDB: 20 * log10(Double(gain))) else { break }
            gainDB += target - loudness
        }
        let gain = Float(pow(10, gainDB / 20))
        let scaled = source.gatedLoudness(gainDB: 20 * log10(Double(gain)))

        // Keep every render separate from the requested destination until all callbacks finish.
        let temporary = directory.appendingPathComponent(".loudness-\(UUID().uuidString)")
            .appendingPathExtension(output.pathExtension)
        defer { try? FileManager.default.removeItem(at: temporary) }
        if source.peak * gain <= Float(pow(10, ceiling / 20)), !scaled.nearGate {
            try render(url, to: temporary, channels: channels, gainDB: gainDB, ceiling: ceiling,
                       progress: { progress(0.5 + $0 / 2) })
            try install(temporary, at: output, source: url, sourceIdentity: sourceIdentity)
            return true
        }

        // Limiting and rounding near a gate can change the loudness. Refine against the rendered
        // audio, keeping the closest result if more gain stops improving the loudness.
        var bestGain = gainDB, bestScale: Float = 1
        var renderedScale: Float = 1
        var bestError = Double.infinity
        var previousLoudness: Double?
        var position = 0.5
        func advance(_ value: Double) { progress(position + (1 - position) * value / 2) }
        for pass in 0..<8 {
            try render(url, to: temporary, channels: channels, gainDB: gainDB, ceiling: ceiling, progress: advance)
            renderedScale = 1
            position += (1 - position) / 2
            let result = try readMeter(temporary, progress: advance)
            position += (1 - position) / 2

            // A varying gain envelope can create new inter-sample peaks. Account for the
            // uniform attenuation needed to keep the measured output within the ceiling.
            let attenuation = result.truePeak > ceiling ? ceiling - result.truePeak - 0.001 : 0
            let scale = Float(pow(10, attenuation / 20))
            let scaled = result.gatedLoudness(gainDB: 20 * log10(Double(scale)))
            var measured = scaled.integrated
            if scale != 1, scaled.nearGate {
                try render(url, to: temporary, channels: channels, gainDB: gainDB, ceiling: ceiling,
                           scale: scale, progress: advance)
                renderedScale = scale
                position += (1 - position) / 2
                measured = try readMeter(temporary, progress: advance).integrated()
                position += (1 - position) / 2
            }
            guard source.integrated() != nil, let loudness = measured else {
                if bestError == .infinity {
                    bestGain = gainDB
                    bestScale = scale
                }
                break
            }
            let error = target - loudness
            if abs(error) < bestError {
                bestGain = gainDB
                bestScale = scale
                bestError = abs(error)
            }
            if pass == 7 || abs(error) <= 0.1 || previousLoudness.map({ abs(loudness - $0) < 0.05 }) == true {
                break
            }
            previousLoudness = loudness
            gainDB += min(6, max(-6, error))
        }
        if bestGain != gainDB || bestScale != renderedScale {
            try render(url, to: temporary, channels: channels, gainDB: bestGain, ceiling: ceiling,
                       scale: bestScale, progress: advance)
        }
        progress(1)
        try install(temporary, at: output, source: url, sourceIdentity: sourceIdentity)
        return true
    }

    private static func resolvedFile(_ url: URL) -> URL {
        let target = (try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting])) ?? url
        return target.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// Compares the paths and the identity of existing files, after following links and aliases.
    private static func isSameFile(_ a: URL, _ b: URL) -> Bool {
        func identity(_ url: URL) -> (any NSObjectProtocol)? {
            try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        }
        let a = resolvedFile(a), b = resolvedFile(b)
        if a.path == b.path { return true }
        guard let first = identity(a), let second = identity(b) else { return false }
        return first.isEqual(second)
    }

    private static func install(_ temporary: URL, at output: URL, source: URL, sourceIdentity: stat) throws {
        try Task.checkCancellation()
        guard !isSameFile(source, output) else { throw AudioError.conversion("the output is the source file") }
        // Check and replace the entry relative to the same open directory, even if a parent
        // symlink changes between the check and the rename. Rename never follows a leaf link.
        let directory = open(output.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        let name = output.lastPathComponent
        var destination = stat()
        if fstatat(directory, name, &destination, 0) == 0 {
            guard destination.st_dev != sourceIdentity.st_dev || destination.st_ino != sourceIdentity.st_ino else {
                throw AudioError.conversion("the output is the source file")
            }
        } else if errno != ENOENT {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard renameat(AT_FDCWD, temporary.path, directory, name) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func render(_ url: URL, to output: URL, channels: Int, gainDB: Double,
                               ceiling: Double, scale: Float = 1, progress: (Double) -> Void) throws {
        let gain = Float(pow(10, gainDB / 20))
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        guard let stored = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                         channels: AVAudioChannelCount(channels), interleaved: true) else {
            throw AudioError.conversion("formats")
        }
        let out = try AVAudioFile(forWriting: output, settings: stored.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        var limiter = PeakLimiter(sampleRate: rate, ceiling: Float(pow(10, ceiling / 20)))
        let ahead = limiter.lookahead
        let interpolator = TruePeak(sampleRate: rate)
        try eachBlock(of: file, channels: channels, after: ahead + TruePeak.after,
                      progress: progress) { planes, count in
            // The limiter runs on the true-peak level of all channels, so they share one gain.
            let levels = interpolator.levels(planes, count: count + ahead).map { $0 * gain }
            var limited = levels, scratch = levels
            limited.withUnsafeMutableBufferPointer { x in scratch.withUnsafeMutableBufferPointer { s in
                limiter.limit(x, count: count, scratch: s)
            } }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: out.processingFormat, frameCapacity: AVAudioFrameCount(count)) else {
                throw AudioError.conversion("buffer")
            }
            buffer.frameLength = AVAudioFrameCount(count)
            for c in 0..<channels {
                let y = buffer.floatChannelData![c]
                for i in 0..<count {
                    let reduction = levels[i] > 0 ? limited[i] / levels[i] : 1
                    y[i] = planes[c][TruePeak.before + i] * gain * reduction * scale
                }
            }
            try out.write(from: buffer)
        }
    }

    /// Streams the file about a second at a time. Each plane holds `TruePeak.before` frames of
    /// history, the `count` frames to process, and `after` following frames (zeros past either end).
    private static func eachBlock(of file: AVAudioFile, channels: Int, after: Int, progress: (Double) -> Void,
                                  _ body: (_ planes: [[Float]], _ count: Int) throws -> Void) throws {
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(max(1, format.sampleRate.rounded()))) else {
            throw AudioError.conversion("buffer")
        }
        var planes = [[Float]](repeating: [Float](repeating: 0, count: TruePeak.before), count: channels)
        var ended = false
        while !ended {
            try Task.checkCancellation()
            progress(Double(file.framePosition) / Double(max(1, file.length)))
            ended = file.framePosition >= file.length
            if !ended {
                try file.read(into: buffer)
                ended = buffer.frameLength == 0
            }
            if ended {
                for c in planes.indices { planes[c] += [Float](repeating: 0, count: after) }
            } else {
                let n = Int(buffer.frameLength), data = buffer.floatChannelData!
                let left = UnsafeBufferPointer(start: data[0], count: n)
                let right = UnsafeBufferPointer(start: data[format.channelCount > 1 ? 1 : 0], count: n)
                if channels == 1 {
                    planes[0].append(contentsOf: zip(left, right).map { 0.5 * ($0 + $1) })
                } else {
                    planes[0].append(contentsOf: left)
                    planes[1].append(contentsOf: right)
                }
            }
            let count = planes[0].count - TruePeak.before - after
            guard count > 0 else { continue }
            try body(planes, count)
            for c in planes.indices { planes[c].removeFirst(count) }
        }
        progress(1)
    }
}

/// Levels between samples, from oversampling to at least 192 kHz and at least 8x to better
/// resolve crests between samples. Each phase is a windowed sinc of 48 taps, long enough
/// to stay flat up to 0.45 of the sample rate.
struct TruePeak {
    /// Frames the filter reads before and after the frame it describes.
    static let before = 23, after = 24
    private static let taps = 48
    private let phases: [[Float]]

    init(sampleRate: Double) {
        let factor = max(8, Int((192_000 / sampleRate).rounded(.up)))
        phases = (1..<factor).map { phase in
            let weights = (0..<Self.taps).map { tap -> Double in
                let distance = Double(tap - Self.before) - Double(phase) / Double(factor)
                let sinc = sin(.pi * distance) / (.pi * distance)
                return sinc * 0.5 * (1 + cos(.pi * distance / Double(Self.taps / 2)))
            }
            let sum = weights.reduce(0, +)
            return weights.map { Float($0 / sum) }
        }
    }

    /// The largest level in any channel at each frame, or between it and the next one.
    func levels(_ planes: [[Float]], count: Int) -> [Float] {
        var out = [Float](repeating: 0, count: count), between = out
        for plane in planes {
            for i in 0..<count { out[i] = max(out[i], abs(plane[Self.before + i])) }
            for phase in phases {
                plane.withUnsafeBufferPointer { x in
                    vDSP_conv(x.baseAddress!, 1, phase, 1, &between, 1, vDSP_Length(count), vDSP_Length(Self.taps))
                }
                for i in 0..<count { out[i] = max(out[i], abs(between[i])) }
            }
        }
        return out
    }
}

/// One second-order filter section.
struct Biquad {
    let b0, b1, b2, a1, a2: Double
    var z1 = 0.0, z2 = 0.0

    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    /// K-weighting stage 1, a high shelf. BS.1770 lists 48 kHz coefficients; these are the
    /// analog parameters behind them, so other sample rates get the same curve.
    static func shelf(_ rate: Double) -> Biquad {
        let k = tan(.pi * 1681.974450955533 / rate), q = 0.7071752369554196
        let vh = pow(10, 3.999843853973347 / 20), vb = pow(vh, 0.4996667741545416)
        let a0 = 1 + k / q + k * k
        return Biquad(b0: (vh + vb * k / q + k * k) / a0, b1: 2 * (k * k - vh) / a0, b2: (vh - vb * k / q + k * k) / a0,
                      a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
    }

    /// K-weighting stage 2, a high-pass.
    static func highPass(_ rate: Double) -> Biquad {
        let k = tan(.pi * 38.13547087602444 / rate), q = 0.5003270373238773
        let a0 = 1 + k / q + k * k
        return Biquad(b0: 1, b1: -2, b2: 1, a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
    }
}

/// BS.1770 loudness of up to two channels, fed in blocks of any size.
struct LoudnessMeter {
    private(set) var peak: Float = 0
    var truePeak: Double { 20 * log10(Double(peak)) }
    private let interpolator: TruePeak
    private var filters: [(shelf: Biquad, highPass: Biquad)]
    /// Gating blocks are 400 ms and overlap by 75%, so energy is summed per 100 ms.
    private let framesPerHop: Double
    private var hops: [Double] = []
    private var nextBoundary: Int
    private var energy = 0.0, frames = 0

    init(sampleRate: Double, channels: Int) {
        interpolator = TruePeak(sampleRate: sampleRate)
        filters = Array(repeating: (Biquad.shelf(sampleRate), Biquad.highPass(sampleRate)), count: channels)
        framesPerHop = max(1, sampleRate / 10)
        nextBoundary = Int(framesPerHop.rounded())
    }

    /// Adds `count` frames; `planes` as in `Loudness.eachBlock`.
    mutating func add(_ planes: [[Float]], count: Int) {
        peak = max(peak, interpolator.levels(planes, count: count).max() ?? 0)
        for i in 0..<count {
            for c in planes.indices {
                let weighted = filters[c].shelf.process(Double(planes[c][TruePeak.before + i]))
                let y = filters[c].highPass.process(weighted)
                energy += y * y
            }
            frames += 1
            if frames == nextBoundary {
                hops.append(energy)
                energy = 0
                nextBoundary = boundary(at: hops.count + 1)
            }
        }
    }

    /// The mean of the blocks above -70 LUFS and within 10 LU of the mean of those, as if the
    /// audio had `gainDB` of gain.
    func integrated(gainDB: Double = 0) -> Double? {
        gatedLoudness(gainDB: gainDB).integrated
    }

    /// Also reports when rounding the scaled samples could change either gate's membership.
    func gatedLoudness(gainDB: Double) -> (integrated: Double?, nearGate: Bool) {
        guard hops.count >= 4 else { return (nil, false) }
        let blocks = (0...(hops.count - 4)).map { start in
            let length = boundary(at: start + 4) - boundary(at: start)
            return hops[start..<(start + 4)].reduce(0, +) / Double(length)
        }
        func lufs(_ power: Double) -> Double { gainDB - 0.691 + 10 * log10(power) }
        // Allow a margin for Float sample rounding and the subsequent K-weighting.
        var nearGate = false
        func mean(above gate: Double) -> Double? {
            let loud = blocks.filter {
                let level = lufs($0)
                if abs(level - gate) < 0.001 { nearGate = true }
                return level > gate
            }
            return loud.isEmpty ? nil : lufs(loud.reduce(0, +) / Double(loud.count))
        }
        guard let ungated = mean(above: -70) else { return (nil, nearGate) }
        let integrated = mean(above: max(-70, ungated - 10))
        return (integrated, nearGate)
    }

    private func boundary(at hop: Int) -> Int {
        Int((Double(hop) * framesPerHop).rounded())
    }
}
