import AVFoundation
import Foundation

/// Mono audio at one sample rate.
public struct MonoAudio: Sendable {
    public var samples: [Float]
    public var sampleRate: Double
    public init(samples: [Float], sampleRate: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
    }
    public var duration: Double { Double(samples.count) / sampleRate }
}

public enum AudioError: Error, CustomStringConvertible {
    case unreadable(URL), conversion(String)
    public var description: String {
        switch self {
        case .unreadable(let url): "Could not read audio: \(url.lastPathComponent)"
        case .conversion(let why): "Audio conversion failed: \(why)"
        }
    }
}

public enum AudioIO {
    /// Decodes with AVAudioFile (the decoder Ferrite and the native renderer use) and
    /// averages channels, exactly like `scripts/decode-source-mono.swift`.
    /// Stops with `CancellationError` when the calling task is cancelled; `progress` gets 0...1.
    public static func decodeMono(_ url: URL, cancel: () throws -> Void = {},
                                  progress: (Double) -> Void = { _ in }) throws -> MonoAudio {
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { throw AudioError.unreadable(url) }
        let format = file.processingFormat
        let channels = Int(format.channelCount)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1 << 16) else {
            throw AudioError.conversion("buffer")
        }
        var out = [Float]()
        out.reserveCapacity(Int(file.length))
        while file.framePosition < file.length {
            try cancel()
            try Task.checkCancellation()
            progress(Double(file.framePosition) / Double(max(1, file.length)))
            try file.read(into: buffer)
            let n = Int(buffer.frameLength)
            if n == 0 { break }
            let data = buffer.floatChannelData!
            if channels == 1 {
                out.append(contentsOf: UnsafeBufferPointer(start: data[0], count: n))
            } else {
                for i in 0..<n {
                    var s: Float = 0
                    for c in 0..<channels { s += data[c][i] / Float(channels) }
                    out.append(s)
                }
            }
        }
        progress(1)
        return MonoAudio(samples: out, sampleRate: format.sampleRate)
    }

    /// Resamples with AVAudioConverter at maximum quality. `cancel` is checked every block
    /// (as is the calling task's cancellation).
    public static func resample(_ audio: MonoAudio, to rate: Double, cancel: () throws -> Void = {}) throws -> MonoAudio {
        if audio.sampleRate == rate { return audio }
        var out = [Float]()
        out.reserveCapacity(Int(Double(audio.samples.count) * rate / audio.sampleRate) + 1024)
        try resample(audio, to: rate, cancel: cancel) { out.append(contentsOf: $0) }
        return MonoAudio(samples: out, sampleRate: rate)
    }

    /// Streaming form: hands each converted block (up to 65,536 frames) to `sink` instead of
    /// collecting the track. The blocks join into exactly what `resample` returns. At the
    /// same rate the samples pass straight through, in blocks of the same size.
    /// `progress` gets the share of `audio` read so far (0...1) after each block.
    public static func resample(_ audio: MonoAudio, to rate: Double, cancel: () throws -> Void = {},
                                progress: (Double) -> Void = { _ in },
                                sink: (UnsafeBufferPointer<Float>) throws -> Void) throws {
        let block = 1 << 16
        if audio.sampleRate == rate {
            try audio.samples.withUnsafeBufferPointer { p in
                var i = 0
                while i < p.count {
                    try cancel()
                    try Task.checkCancellation()
                    let n = min(block, p.count - i)
                    try sink(UnsafeBufferPointer(rebasing: p[i..<(i + n)]))
                    i += n
                    progress(Double(i) / Double(p.count))
                }
            }
            return
        }
        guard let src = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: audio.sampleRate, channels: 1, interleaved: false),
              let dst = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: src, to: dst) else { throw AudioError.conversion("formats") }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        var offset = 0
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: AVAudioFrameCount(block)) else {
            throw AudioError.conversion("buffer")
        }
        var finished = false
        while !finished {
            try cancel()
            try Task.checkCancellation()
            var status = AVAudioConverterOutputStatus.haveData
            var error: NSError?
            outBuf.frameLength = 0
            status = converter.convert(to: outBuf, error: &error) { count, inputStatus in
                let n = min(Int(count), audio.samples.count - offset)
                if n <= 0 { inputStatus.pointee = .endOfStream; return nil }
                let buf = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: AVAudioFrameCount(n))!
                buf.frameLength = AVAudioFrameCount(n)
                audio.samples.withUnsafeBufferPointer { p in
                    buf.floatChannelData![0].update(from: p.baseAddress! + offset, count: n)
                }
                offset += n
                inputStatus.pointee = .haveData
                return buf
            }
            if let error { throw AudioError.conversion(error.localizedDescription) }
            try sink(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: Int(outBuf.frameLength)))
            progress(Double(offset) / Double(max(1, audio.samples.count)))
            if status == .endOfStream || status == .error { finished = true }
        }
    }
}
