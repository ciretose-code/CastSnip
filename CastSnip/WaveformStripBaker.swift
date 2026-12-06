//
//  WaveformStripBaker.swift
//  CastSnip
//
//  Offscreen CG bake of a waveform strip (regions + bars) for CALayer.contents.
//  Marker lines/handles are live layers on WaveformDetailSurface so they track during drag.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreGraphics
import Foundation

enum WaveformStripBaker {
    struct MarkerDTO: Sendable {
        var time: TimeInterval
        var end: TimeInterval?
        var red: CGFloat
        var green: CGFloat
        var blue: CGFloat
        var alpha: CGFloat
        var isSelected: Bool
        var isLocked: Bool
        var lineWidth: CGFloat
    }

    struct Input: Sendable {
        var size: CGSize
        var scale: CGFloat
        var stripStart: TimeInterval
        var stripDuration: TimeInterval
        var audioDuration: TimeInterval
        var overview: [Float]
        var overviewBucketDuration: TimeInterval
        var tiles: [Int: [Float]]
        var markers: [MarkerDTO]
        /// When set (tight zooms), per-pixel-column min/max is read straight from this file
        /// instead of upsampling 0.1 s tiles. `peakScale` is the overview's raw maximum.
        var fineURL: URL?
        var peakScale: Float = 0
        /// Waveform stroke colour, like the editor's lane colour.
        var stroke: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) = (0.4, 0.4, 0.4, 0.85)
    }

    /// Windows up to this wide read per-column peaks from the file; wider ones use the tiles/overview.
    nonisolated static let maxFineViewport: TimeInterval = 30

    /// One (min, max) pair per pixel column, from 0…1 magnitude buckets (symmetric).
    nonisolated static func symmetricColumns(from buckets: [Float], count columns: Int) -> [Float] {
        guard columns > 0, !buckets.isEmpty else { return [] }
        let perColumn = Double(buckets.count) / Double(columns)
        var out = [Float](repeating: 0, count: columns * 2)
        for c in 0..<columns {
            let first = min(Int(floor(Double(c) * perColumn)), buckets.count - 1)
            let last = min(max(first + 1, Int(floor(Double(c + 1) * perColumn))), buckets.count)
            let peak = buckets[first..<last].max() ?? 0
            out[2 * c] = -peak
            out[2 * c + 1] = peak
        }
        return out
    }

    private final class FineCache: @unchecked Sendable {
        private let lock = NSLock()
        private var key: String?
        private var value: [Float] = []
        func get(_ k: String) -> [Float]? { lock.lock(); defer { lock.unlock() }; return key == k ? value : nil }
        func set(_ k: String, _ v: [Float]) { lock.lock(); key = k; value = v; lock.unlock() }
    }
    private nonisolated static let fineCache = FineCache()

    /// Raw min/max per column for the strip, normalized to the overview scale (-1…1).
    nonisolated static func fineColumns(_ input: Input, columns: Int) -> [Float]? {
        guard let url = input.fineURL, input.peakScale > 0, columns > 0, input.stripDuration > 0 else { return nil }
        let key = "\(url.path)|\(input.stripStart)|\(input.stripDuration)|\(columns)|\(input.peakScale)"
        if let hit = fineCache.get(key) { return hit }
        guard let reader = try? AudioFilePeakReader(url: url) else { return nil }
        let startFrame = Int64((input.stripStart * reader.sampleRate).rounded())
        let bucketFrames = max(1, Int(input.stripDuration * reader.sampleRate / Double(columns)))
        // A cancelled bake (a newer pan/zoom superseded it) throws here and stops decoding.
        guard var raw = try? reader.minMaxPeaks(startFrame: startFrame, bucketFrames: bucketFrames, bucketCount: columns) else { return nil }
        let scale = input.peakScale
        raw = raw.map { max(-1, min($0 / scale, 1)) }
        fineCache.set(key, raw)
        return raw
    }

    /// Vertical bar for one amplitude sample in strip coordinates (y grows downward).
    /// Full-scale bars use ~80% of strip height and stay vertically centered.
    nonisolated static func amplitudeBarRect(
        sample: Float,
        x: CGFloat,
        barWidth: CGFloat,
        height: CGFloat
    ) -> CGRect {
        let midHeight = height / 2
        let barHeight = CGFloat(sample) * height * 0.8
        return CGRect(
            x: x,
            y: midHeight - barHeight / 2,
            width: max(barWidth - 0.5, 1),
            height: max(barHeight, 1)
        )
    }

    /// Capsule ends — half the bar width, capped by half the height.
    nonisolated static func amplitudeBarCornerRadius(for rect: CGRect) -> CGFloat {
        min(rect.width, rect.height) / 2
    }

    nonisolated static func bake(_ input: Input) -> CGImage? {
        let scale = max(input.scale, 1)
        let pixelWidth = max(1, Int((input.size.width * scale).rounded()))
        let pixelHeight = max(1, Int((input.size.height * scale).rounded()))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.translateBy(x: 0, y: CGFloat(pixelHeight))
        ctx.scaleBy(x: scale, y: -scale)

        let width = input.size.width
        let height = input.size.height
        let stripStart = input.stripStart
        let stripDuration = input.stripDuration
        let audioDuration = input.audioDuration

        for marker in input.markers {
            let end = marker.end ?? audioDuration
            guard end > stripStart, marker.time < stripStart + stripDuration else { continue }
            let x0 = xPosition(time: marker.time, stripStart: stripStart, stripDuration: stripDuration, width: width)
            let x1 = xPosition(time: end, stripStart: stripStart, stripDuration: stripDuration, width: width)
            // The editor's chapter regions: a 3 pt band of the chapter colour along the edge next to
            // the ruler, and a faint wash over the selected chapter only.
            let regionWidth = max(x1 - x0, 0)
            func fill(_ rect: CGRect, opacity: CGFloat) {
                ctx.setFillColor(CGColor(red: marker.red, green: marker.green, blue: marker.blue,
                                         alpha: marker.alpha * opacity))
                ctx.fill(rect)
            }
            if marker.isSelected {
                fill(CGRect(x: x0, y: 0, width: regionWidth, height: height), opacity: 0.08)
            }
            fill(CGRect(x: x0, y: height - 3, width: regionWidth, height: 3), opacity: marker.isSelected ? 1 : 0.7)
        }

        let columns = max(1, Int(floor(width)))
        var envelope: [Float]?
        if input.stripDuration <= maxFineViewport * WaveformStripMath.widthInViewports {
            envelope = fineColumns(input, columns: columns)
            if envelope == nil, Task.isCancelled { return nil }
        }
        if envelope == nil {
            let visibleBuckets: [Float]
            if stripDuration <= WaveformPeakStore.maxDetailWindow {
                visibleBuckets = WaveformSampling.viewportPeaks(
                    overview: input.overview,
                    overviewBucketDuration: input.overviewBucketDuration,
                    tiles: input.tiles,
                    tileDuration: WaveformPeakStore.tileDuration,
                    detailBucketDuration: WaveformPeakStore.detailBucketDuration,
                    start: stripStart,
                    end: stripStart + stripDuration
                )
            } else {
                visibleBuckets = WaveformSampling.samplesForViewport(
                    samples: input.overview,
                    audioDuration: audioDuration,
                    viewportStart: stripStart,
                    viewportDuration: stripDuration,
                    bucketDuration: input.overviewBucketDuration
                )
            }
            envelope = symmetricColumns(from: visibleBuckets, count: columns)
        }

        // The editor's style: one vertical min/max stroke per pixel column.
        if let p = envelope, !p.isEmpty {
            let mid = height / 2
            let half = height / 2 - 2
            let colWidth = width / CGFloat(columns)
            ctx.setStrokeColor(CGColor(red: input.stroke.r, green: input.stroke.g, blue: input.stroke.b, alpha: input.stroke.a))
            ctx.setLineWidth(max(1, colWidth))
            for c in 0..<min(columns, p.count / 2) {
                let lo = CGFloat(p[2 * c]), hi = CGFloat(p[2 * c + 1])
                let x = (CGFloat(c) + 0.5) * colWidth
                // y grows downward: max is above the midline
                ctx.move(to: CGPoint(x: x, y: mid - min(1, hi) * half))
                ctx.addLine(to: CGPoint(x: x, y: mid - max(-1, lo) * half + 0.5))
            }
            ctx.strokePath()
        }

        return ctx.makeImage()
    }

    nonisolated private static func xPosition(
        time: TimeInterval,
        stripStart: TimeInterval,
        stripDuration: TimeInterval,
        width: CGFloat
    ) -> CGFloat {
        guard stripDuration > 0 else { return 0 }
        return CGFloat((time - stripStart) / stripDuration) * width
    }
}
