import Foundation

/// A detected filler event on one track (seconds at 100 fps).
public struct FillerEvent: Codable, Sendable, Equatable {
    public var track: Int
    public var startSec: Double
    public var endSec: Double
    public var score: Float
}

/// Port of `filler_model/decode.py`: 5-frame centred moving average (edges
/// replicated), hysteresis (low/high), merge gaps < 5 frames, keep 8-150 frames.
/// Score is the mean raw probability over the span.
public enum FillerDecoder {
    public static func decode(_ p: [Float], high: Float, low: Float, size: Int = 5, mergeGap: Int = 5,
                              minFrames: Int = 8, maxFrames: Int = 150, fps: Double = 100) -> [(Double, Double, Float)] {
        let n = p.count
        guard n > 0 else { return [] }
        let half = size / 2
        var smooth = [Float](repeating: 0, count: n)
        for i in 0..<n {
            var s: Float = 0
            for k in -half...half { s += p[min(n - 1, max(0, i + k))] }
            smooth[i] = s / Float(size)
        }
        var spans: [[Int]] = []
        var i = 0
        while i < n {
            guard smooth[i] >= low else { i += 1; continue }
            var j = i
            var peak = false
            while j < n && smooth[j] >= low { if smooth[j] >= high { peak = true }; j += 1 }
            if peak {
                if let last = spans.last, i - last[1] < mergeGap { spans[spans.count - 1][1] = j } else { spans.append([i, j]) }
            }
            i = j
        }
        return spans.compactMap { s in
            let (a, b) = (s[0], s[1])
            guard b - a >= minFrames, b - a <= maxFrames else { return nil }
            let mean = p[a..<b].reduce(0, +) / Float(b - a)
            return (Double(a) / fps, Double(b) / fps, mean)
        }
    }
}
