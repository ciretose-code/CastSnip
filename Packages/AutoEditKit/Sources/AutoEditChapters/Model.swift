import Foundation

/// The boundary scorer: a logistic model over `ChapterFeatures` rows plus the
/// peak-picking settings chosen on development episodes. Written by
/// `chapters/train.py`; shipped as `Resources/chapter-model.json`.
public struct ChapterModel: Codable, Sendable {
    public var format: String
    public var formatVersion: Int
    public var modelID: String
    public var featureVersion: String
    public var hashBuckets: Int
    public var denseNames: [String]
    /// dense weights, then `hashBuckets` sparse weights (feature scaling already folded in).
    public var weights: [Float]
    public var threshold: Float
    public var separation: Double
    public var lookback: Double
    public var anchorRatio: Float
    public var minStart: Double
    public var trainingEpisodes: [Int]?
    public var heldOutEpisodes: [Int]?
    public var notes: String?

    public static func load(_ url: URL) throws -> ChapterModel {
        let m = try JSONDecoder().decode(ChapterModel.self, from: Data(contentsOf: url))
        try m.validate()
        return m
    }

    public static func bundled() throws -> ChapterModel {
        guard let url = Bundle.module.url(forResource: "chapter-model", withExtension: "json") else {
            throw ChapterError.badModel("bundled model missing")
        }
        return try load(url)
    }

    public func validate() throws {
        guard format == "autoedit-chapter-model", formatVersion == 1 else { throw ChapterError.badModel("unsupported format \(format) v\(formatVersion)") }
        guard featureVersion == ChapterFeatures.featureVersion else { throw ChapterError.badModel("feature version \(featureVersion)") }
        guard denseNames == ChapterFeatures.denseNames else { throw ChapterError.badModel("feature layout differs from this build") }
        guard weights.count == denseNames.count + hashBuckets, weights.allSatisfy(\.isFinite) else { throw ChapterError.badModel("weights") }
    }

    /// Boundary probability for each unit.
    public func scores(_ f: ChapterFeatures) -> [Float] {
        let d = denseNames.count
        return zip(f.dense, f.sparse).map { dense, sparse in
            var z: Float = 0
            for k in 0..<d { z += weights[k] * dense[k] }
            for (k, v) in sparse where k < hashBuckets { z += weights[d + k] * v }
            return 1 / (1 + exp(-z))
        }
    }
}
