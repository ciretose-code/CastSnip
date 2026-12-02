import Testing
import Foundation
import AVFoundation
import LAME
@testable import CastSnip

struct LameEncoderTests {

    /// Fails while CastSnip still links BB9z 3.100.x; passes on LAME 4.x.
    @Test func linkedLibraryIsLAME4() {
        let version = String(cString: get_lame_version())
        #expect(version.hasPrefix("4."), "expected LAME 4.x, got \(version)")
    }

    @Test func encodesSyntheticWAVToMPEGLayerIII() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-lame-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("tone.wav")
        try ProductionAudioFixtures.writeSineWAV(to: input, duration: 0.4)
        let output = directory.appendingPathComponent("tone.mp3")

        try LameEncoder.encode(from: input, to: output)

        #expect(FileManager.default.fileExists(atPath: output.path))
        let data = try Data(contentsOf: output)
        #expect(data.count > 128)
        #expect(isMPEGAudio(data))
    }

    @Test func reportsProgressFromZeroToOne() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-lame-progress-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("tone.wav")
        try ProductionAudioFixtures.writeSineWAV(to: input, duration: 0.4)
        let output = directory.appendingPathComponent("tone.mp3")

        var progressValues: [Double] = []
        try LameEncoder.encode(from: input, to: output) { progressValues.append($0) }

        #expect(progressValues.contains { $0 == 0 || $0 > 0 })
        #expect(progressValues.contains { $0 >= 1 })
        #expect(progressValues.allSatisfy { $0 >= 0 && $0 <= 1 })
    }

    @Test func throwsAClearErrorWhenInputCannotBeRead() {
        let missing = URL(fileURLWithPath: "/tmp/castsnip-missing-\(UUID().uuidString).wav")
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-lame-fail-\(UUID().uuidString).mp3")

        #expect(throws: (any Error).self) {
            try LameEncoder.encode(from: missing, to: output)
        }
    }

    @Test func lowerBitrateProducesSmallerFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-lame-bitrate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("tone.wav")
        try ProductionAudioFixtures.writeSineWAV(to: input, duration: 1.0)
        let low = directory.appendingPathComponent("64.mp3")
        let high = directory.appendingPathComponent("192.mp3")

        try LameEncoder.encode(from: input, to: low, bitrateKbps: 64)
        try LameEncoder.encode(from: input, to: high, bitrateKbps: 192)

        let lowSize = try Data(contentsOf: low).count
        let highSize = try Data(contentsOf: high).count
        #expect(lowSize < highSize)
    }

    /// The show format: a 48 kHz source comes out 96 kbps CBR, mono, 44.1 kHz, at about
    /// 0.72 MB per minute (96 000 bit/s x 60 / 8), the size of the published episodes.
    @Test func showFormatIsMono44kAt96kbps() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-lame-show-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("tone48.wav")
        try ProductionAudioFixtures.writeSineWAV(to: input, duration: 6.0, sampleRate: 48_000)
        let mono = directory.appendingPathComponent("mono.mp3")
        let stereo = directory.appendingPathComponent("stereo.mp3")
        try LameEncoder.encode(from: input, to: mono, bitrateKbps: 96, channels: .mono, outputSampleRate: 44_100)
        try LameEncoder.encode(from: input, to: stereo, bitrateKbps: 96, channels: .stereo)

        let file = try AVAudioFile(forReading: mono)
        #expect(file.fileFormat.channelCount == 1)
        #expect(file.fileFormat.sampleRate == 44_100)
        #expect(abs(Double(file.length) / 44_100 - 6.0) < 0.1)
        let s = try AVAudioFile(forReading: stereo)
        #expect(s.fileFormat.channelCount == 2)
        #expect(s.fileFormat.sampleRate == 48_000)

        let bytes = Double(try Data(contentsOf: mono).count)
        let perMinute = bytes / 6.0 * 60 / 1_000_000
        #expect(abs(perMinute - 0.72) < 0.04, "\(perMinute) MB/min")
        // MPEG-1 Layer III header: bitrate index 7 = 96 kbps, rate index 0 = 44.1 kHz, mode 3 = mono
        let data = try Data(contentsOf: mono)
        if let i = (0..<(data.count - 4)).first(where: { data[$0] == 0xFF && data[$0 + 1] & 0xE0 == 0xE0 }) {
            #expect(data[i + 2] >> 4 == 7)
            #expect((data[i + 2] >> 2) & 0x3 == 0)
            #expect(data[i + 3] >> 6 == 3)
        } else {
            Issue.record("no MPEG frame header")
        }
    }

    private func isMPEGAudio(_ data: Data) -> Bool {
        guard data.count >= 3 else { return false }
        if data.starts(with: [0x49, 0x44, 0x33]) { return true }
        if data[0] == 0xFF && (data[1] == 0xFB || data[1] == 0xF3) { return true }
        return false
    }
}
