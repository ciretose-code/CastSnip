import Testing
import Foundation
import AVFoundation
@testable import CastSnip

struct WaveformMinMaxTests {
    private func writeWAV(_ samples: [Float]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("minmax-\(UUID().uuidString).wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8000, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (i, s) in samples.enumerated() { buffer.floatChannelData![0][i] = s }
        try file.write(from: buffer)
        return url
    }

    /// Three 100-frame buckets: all positive, all negative, mixed. A read capacity of 64
    /// makes every bucket straddle two reads.
    @Test func minMaxKeepsSignAndCarriesBucketsAcrossReads() throws {
        func ramp(_ lo: Float, _ hi: Float) -> [Float] { (0..<100).map { lo + (hi - lo) * Float($0) / 99 } }
        let samples = ramp(0.2, 0.6) + ramp(-0.6, -0.2) + ramp(-0.5, 0.7)
        let url = try writeWAV(samples)
        defer { try? FileManager.default.removeItem(at: url) }

        let reader = try AudioFilePeakReader(url: url, readCapacity: 64)
        let mm = try reader.minMaxPeaks(startFrame: 0, bucketFrames: 100, bucketCount: 3)

        #expect(mm.count == 6)
        // positive-only bucket: min is 0.2, not 0
        #expect(abs(mm[0] - 0.2) < 1e-5 && abs(mm[1] - 0.6) < 1e-5)
        // negative-only bucket: max is -0.2, not 0
        #expect(abs(mm[2] + 0.6) < 1e-5 && abs(mm[3] + 0.2) < 1e-5)
        #expect(abs(mm[4] + 0.5) < 1e-5 && abs(mm[5] - 0.7) < 1e-5)
    }

    @Test func partialLastBucketIsReported() throws {
        let url = try writeWAV((0..<150).map { _ in Float(0.3) })
        defer { try? FileManager.default.removeItem(at: url) }
        let reader = try AudioFilePeakReader(url: url, readCapacity: 64)
        let mm = try reader.minMaxPeaks(startFrame: 0, bucketFrames: 100, bucketCount: 2)
        #expect(mm.count == 4)
        #expect(abs(mm[2] - 0.3) < 1e-5 && abs(mm[3] - 0.3) < 1e-5)
    }
}
