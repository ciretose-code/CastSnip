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
            let rect = CGRect(x: x0, y: 0, width: max(x1 - x0, 0), height: height)
            let opacity: CGFloat = marker.isSelected ? 0.24 : 0.10
            ctx.setFillColor(CGColor(
                red: marker.red,
                green: marker.green,
                blue: marker.blue,
                alpha: marker.alpha * opacity
            ))
            ctx.fill(rect)
        }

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

        if !visibleBuckets.isEmpty {
            let targetBarCount = max(1, Int(floor(width)))
            let bars = WaveformSampling.downsample(buckets: visibleBuckets, maxBars: targetBarCount)
            let barWidth = width / CGFloat(bars.count)
            ctx.setFillColor(PlatformColor.platformLabel.withAlphaComponent(0.55).cgColor)

            for (index, sample) in bars.enumerated() {
                let x = CGFloat(index) * barWidth
                let rect = amplitudeBarRect(
                    sample: sample,
                    x: x,
                    barWidth: barWidth,
                    height: height
                )
                let radius = amplitudeBarCornerRadius(for: rect)
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.fillPath()
            }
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
