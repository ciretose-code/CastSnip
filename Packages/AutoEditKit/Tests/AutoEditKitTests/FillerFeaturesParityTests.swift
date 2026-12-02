import CryptoKit
import XCTest
@testable import AutoEditKit

/// Guard for streamed filler features: the iPad and the Mac must make exactly the same
/// filler edits, so streaming the resampler
/// into the featurizer (and storing mel as Float16) must not change a single value.
///
/// The golden hashes were recorded with the whole-track code before the streamed one
/// existed (`FillerFeatures.compute(AudioIO.resample(x, to: 16000))`, macOS arm64).
/// Never update them for a storage or streaming change.
final class FillerFeaturesParityTests: XCTestCase {
    // (seed, source rate, seconds) -> (frames, mel SHA-256 of the Float32 values, energy SHA-256)
    static let golden: [(UInt64, Double, Double, Int, String, String)] = [
        (1, 44100, 60, 6000, "6f560a463292889b032f790a43304724e80a613150fc7196a94290f0b908586c",
         "a8e7fc8606333c9de4d4e5e81ee69403a2f67a1dd8bd95d8b214500b2aa94a70"),
        (2, 48000, 60, 6000, "ea9d8ae90c3282512c3507e7a5e0508a7c9eddbbdd44e47789d65089bb82182e",
         "84ac9bed71b16ff4d5ba1420002b37f49ebfb5405253518d3cf37154fdfc4667"),
        (3, 44100, 7.3017, 731, "0a04ced3bf5941a9f320571f3177a42e0344c0d3c0f25320294168bd5d2ad779",
         "ba6f631e5606b09be699254fffd7b6703f46d246595851d9df19d7805bf7fe41"),
        (4, 22050, 0.013, 2, "8dc27d8f17f5c6cccbe9fda08b7e293f82ed7626d9ad67dd9fb43490bf8203ec",
         "b587b24a7a9383d70eed621fc809c2aed6fef6b0f17f897bafd1356c0e130c00"),
        (5, 16000, 3.00731, 301, "11ffd5e18ace16a066aa413978d56c522ec0d8d05629279d67cd8c6996bd11cb",
         "1223ac02f2835295531f2f389c6fc1f9b84f85389740a4c7506b6ace1f63895c"),   // same rate: no resampling
    ]

    /// `extract` (what detectFillers uses) and the whole-track path both match the hashes
    /// recorded before streaming existed.
    func testStreamedFeaturesMatchGolden() throws {
        for (seed, rate, seconds, frames, melHash, energyHash) in Self.golden {
            let audio = MonoAudio(samples: Self.signal(seed: seed, seconds: seconds, rate: rate), sampleRate: rate)
            let streamed = try FillerFeatures.extract(audio)
            let whole = FillerFeatures.compute(try AudioIO.resample(audio, to: FillerFeatures.rate))
            for (name, f) in [("extract", streamed), ("compute", whole)] {
                XCTAssertEqual(f.frames, frames, "\(name) seed \(seed)")
                XCTAssertEqual(Self.hash(f.mel), melHash, "\(name) seed \(seed): mel changed")
                XCTAssertEqual(Self.hash(f.energy), energyHash, "\(name) seed \(seed): energy changed")
            }
            XCTAssertEqual(streamed.mel16.count, frames * FillerFeatures.bins)
        }
    }

    /// Any block sizes (smaller than a hop, odd, straddling windows, larger than the
    /// resampler's) give exactly the whole-track features, including the padded tail.
    func testFeaturizerBlockSizesDoNotMatter() throws {
        let x = try AudioIO.resample(MonoAudio(samples: Self.signal(seed: 3, seconds: 7.3017, rate: 44100), sampleRate: 44100), to: 16000).samples
        let whole = FillerFeatures.compute(MonoAudio(samples: x, sampleRate: 16000))
        for block in [1, 159, 160, 399, 401, 4097, 65536, 200_000] {
            var f = FillerFeatures.Featurizer()
            var i = 0
            x.withUnsafeBufferPointer { p in
                while i < p.count { let n = min(block, p.count - i); f.append(UnsafeBufferPointer(rebasing: p[i..<(i + n)])); i += n }
            }
            let r = f.finish()
            XCTAssertEqual(r.frames, whole.frames, "block \(block)")
            XCTAssertEqual(r.mel16, whole.mel16, "block \(block)")
            XCTAssertEqual(r.energy, whole.energy, "block \(block)")
        }
        var empty = FillerFeatures.Featurizer()
        XCTAssertEqual(empty.finish().frames, 0)
    }

    /// The streaming resampler's blocks join into exactly what `resample` returns.
    func testResampleSinkJoinsIntoResample() throws {
        let audio = MonoAudio(samples: Self.signal(seed: 1, seconds: 9.1, rate: 48000), sampleRate: 48000)
        var joined: [Float] = []
        try AudioIO.resample(audio, to: 16000) { joined.append(contentsOf: $0) }
        XCTAssertEqual(joined, try AudioIO.resample(audio, to: 16000).samples)
    }

    /// mel16 stores exactly the Float values the model used to get.
    func testMelFloat16IsLossless() throws {
        let f = try FillerFeatures.extract(MonoAudio(samples: Self.signal(seed: 2, seconds: 2, rate: 44100), sampleRate: 44100))
        XCTAssertEqual(f.mel.map { Float(MelSample($0)) }, f.mel)
        XCTAssertEqual(f.mel, f.mel16.map { Float($0) })
    }
    /// Deterministic speech-like signal: voiced bursts (harmonics + noise), quiet gaps.
    static func signal(seed: UInt64, seconds: Double, rate: Double) -> [Float] {
        var state = seed
        func noise() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53) * 2 - 1
        }
        let n = Int(seconds * rate)
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let t = Double(i) / rate
            let phrase = t.truncatingRemainder(dividingBy: 2.7)
            let f0 = 110 + 30 * Double(seed % 3) + 20 * sin(2 * .pi * 0.4 * t)
            let voiced = phrase < 1.9
            var v = 0.0005 * noise()
            if voiced {
                for h in 1...6 { v += 0.12 / Double(h) * sin(2 * .pi * f0 * Double(h) * t) }
                v += 0.05 * noise()
                v *= 0.5 + 0.5 * sin(.pi * phrase / 1.9)
            }
            x[i] = Float(v)
        }
        return x
    }

    static func hash<T>(_ x: [T]) -> String {
        x.withUnsafeBytes { SHA256.hash(data: $0) }.map { String(format: "%02x", $0) }.joined()
    }
}
