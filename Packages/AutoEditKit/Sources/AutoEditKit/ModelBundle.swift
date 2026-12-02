import CoreML
import Foundation

/// A replaceable detector: `<id>.autoeditmodel/` holding `Detector.mlmodelc` and
/// `manifest.json` (written by `filler_model/export_coreml.py`). Everything that
/// depends on the model (thresholds, chunking, edge settings) lives in the manifest,
/// so shipping a new model never requires code changes.
public struct ModelManifest: Codable, Sendable {
    public struct Input: Codable, Sendable { public var name: String; public var paired: Bool; public var melBins: Int; public var otherTrackPadValue: Float }
    public struct Output: Codable, Sendable { public var name: String; public var softmax: Bool }
    public struct Chunking: Codable, Sendable { public var chunk: Int; public var context: Int; public var maxFrames: Int }
    public struct Decoding: Codable, Sendable {
        public var fillerClass: Int; public var high: Float; public var low: Float
        public var smoothFrames: Int; public var mergeGapFrames: Int; public var minFrames: Int; public var maxFrames: Int
        public var framesPerSecond: Int
    }
    public struct Tiers: Codable, Sendable { public var tAuto: Float }
    public struct Edges: Codable, Sendable {
        public var threshold: Float; public var fade: Double; public var `guard`: Double
        public var bridge: Int; public var flicker: Int; public var isolationGap: Double
        public var otherSpeechFraction: Double; public var roleWindow: Double; public var minimumFade: Double
    }
    public var format: String
    public var formatVersion: Int
    public var modelID: String
    public var freezeID: String?
    public var checkpointSha256: String
    public var trainingEpisodes: [Int]
    public var classes: [String]
    public var input: Input
    public var output: Output
    public var chunking: Chunking
    public var decoding: Decoding
    public var tiers: Tiers
    public var edges: Edges
}

public final class FillerModel: @unchecked Sendable {
    public let manifest: ModelManifest
    public let url: URL
    private let model: MLModel

    public init(bundle url: URL, computeUnits: MLComputeUnits = .cpuOnly) throws {
        self.url = url
        manifest = try JSONDecoder().decode(ModelManifest.self, from: Data(contentsOf: url.appendingPathComponent("manifest.json")))
        guard manifest.format == "autoeditmodel", manifest.formatVersion == 1 else {
            throw AudioError.conversion("unsupported model bundle \(manifest.format) v\(manifest.formatVersion)")
        }
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        model = try MLModel(contentsOf: url.appendingPathComponent("Detector.mlmodelc"), configuration: config)
    }

    public var speechClass: Int { manifest.classes.firstIndex(of: "speech") ?? 1 }

    /// Per-frame class probabilities (classes x frames, row-major) for `track`, given
    /// both tracks' features. Chunked exactly like `filler_model/infer.predict`.
    /// Stops with `CancellationError` when the calling task is cancelled; `progress` gets 0...1.
    public func probabilities(track: Int, features: [FillerFeatures], cancel: () throws -> Void = {},
                              progress: (Double) -> Void = { _ in }) throws -> [[Float]] {
        let bins = manifest.input.melBins
        let own = features[track]
        let other = features[1 - track]
        let n = own.frames
        let channels = manifest.input.paired ? 2 * bins : bins
        let classes = manifest.classes.count
        var out = Array(repeating: [Float](repeating: 0, count: n), count: classes)
        let chunk = manifest.chunking.chunk, ctx = manifest.chunking.context
        var start = 0
        while start < n {
            try cancel()
            try Task.checkCancellation()
            progress(Double(start) / Double(n))
            let end = min(start + chunk, n)
            // Core ML's input and output arrays are autoreleased: drain them every chunk
            try autoreleasepool {
                let a = max(0, start - ctx), b = min(n, end + ctx)
                let len = b - a
                let array = try MLMultiArray(shape: [1, NSNumber(value: channels), NSNumber(value: len)], dataType: .float32)
                let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: channels * len)
                for t in 0..<len {
                    let f = a + t
                    for c in 0..<bins { ptr[c * len + t] = Float(own.mel16[f * bins + c]) }
                    if manifest.input.paired {
                        for c in 0..<bins {
                            ptr[(bins + c) * len + t] = f < other.frames ? Float(other.mel16[f * bins + c]) : manifest.input.otherTrackPadValue
                        }
                    }
                }
                let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [manifest.input.name: array]))
                guard let probs = result.featureValue(for: manifest.output.name)?.multiArrayValue else {
                    throw AudioError.conversion("model output missing")
                }
                let strides = probs.strides.map(\.intValue)
                let p = probs.dataPointer.bindMemory(to: Float.self, capacity: probs.count)
                precondition(probs.dataType == .float32)
                for k in 0..<classes {
                    for t in start..<end { out[k][t] = p[k * strides[1] + (t - a) * strides[2]] }
                }
            }
            start = end
        }
        progress(1)
        return out
    }
}
