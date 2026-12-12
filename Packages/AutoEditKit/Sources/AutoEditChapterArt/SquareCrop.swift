import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import Vision

public enum ImageDecodeError: Error, LocalizedError, Equatable {
    case undecodable
    case tooSmall(width: Int, height: Int)
    case encodeFailed

    public var errorDescription: String? {
        switch self {
        case .undecodable: "The image couldn't be decoded"
        case .tooSmall(let w, let h): "The image is too small (\(w)×\(h))"
        case .encodeFailed: "The image couldn't be encoded as JPEG"
        }
    }
}

/// Decoding and encoding helpers.
public enum ArtImage {
    /// Decode with EXIF orientation applied, at full size (or at most `maxPixel` on the long side).
    public static func decode(_ data: Data, maxPixel: Int? = nil) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0 else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0, h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let longSide = max(w, h)
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceShouldCacheImmediately: true,
                                     kCGImageSourceThumbnailMaxPixelSize: min(maxPixel ?? longSide, max(longSide, 1))]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// File extension for the image data's type ("jpg", "png", "webp", …), or "img".
    public static func fileExtension(_ data: Data) -> String {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(src) as String?,
              let ut = UTType(type) else { return "img" }
        if ut.conforms(to: .jpeg) { return "jpg" }
        return ut.preferredFilenameExtension ?? "img"
    }

    /// JPEG at the highest quality from a short ladder that fits `maxBytes`.
    public static func jpeg(_ image: CGImage, maxBytes: Int = 500_000) throws -> Data {
        var last: Data?
        for q in [0.86, 0.8, 0.72, 0.64, 0.55, 0.45] {
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { throw ImageDecodeError.encodeFailed }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: q] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { throw ImageDecodeError.encodeFailed }
            last = out as Data
            if out.length <= maxBytes { return out as Data }
        }
        return last!
    }

    static func context(_ w: Int, _ h: Int) -> CGContext? {
        CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    }
}

/// Square chapter art from any image: a crop window placed on the salient region (Vision attention
/// and objectness saliency, faces), avoiding windows that slice through text lines. When every
/// square window would cut text badly, the whole image is fitted on a blurred fill instead.
public struct SquareCropper: Sendable {
    public enum Mode: String, Codable, Sendable { case crop, fit }

    public struct Plan: Codable, Sendable, Equatable {
        public var mode: Mode
        /// Crop rectangle in source pixels (top-left origin). For `.fit`, the whole image.
        public var x: Int, y: Int, side: Int
        public var sourceWidth: Int, sourceHeight: Int
        /// How much text the chosen window cuts (0 = none), for diagnostics.
        public var textCut: Double
    }

    public struct Analysis: Sendable {
        /// Attention saliency heat map, row-major, top row first, `gridW × gridH`.
        public var heat: [Float] = []
        public var gridW = 0, gridH = 0
        /// Boxes in normalized top-left coordinates.
        public var objects: [CGRect] = []
        public var faces: [CGRect] = []
        public var text: [CGRect] = []
        public init() {}
    }

    public var outputSide = 1400
    public var minimumOutputSide = 600
    /// Images whose short side is under this are rejected outright.
    public var minimumSourceSide = 300
    public var maxBytes = 500_000
    /// Text-cut score above which a fitted (letterboxed) square is used instead of a crop.
    public var fitThreshold = 0.6

    public init() {}

    // MARK: Analysis

    public static func analyze(_ image: CGImage) -> Analysis {
        var a = Analysis()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let attention = VNGenerateAttentionBasedSaliencyImageRequest()
        let objectness = VNGenerateObjectnessBasedSaliencyImageRequest()
        let faces = VNDetectFaceRectanglesRequest()
        let text = VNRecognizeTextRequest()
        text.recognitionLevel = .fast
        text.usesLanguageCorrection = false
        try? handler.perform([attention, objectness, faces, text])
        func flip(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height) }
        if let obs = attention.results?.first {
            let pb = obs.pixelBuffer
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
            if let base = CVPixelBufferGetBaseAddress(pb), CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_OneComponent32Float {
                a.gridW = w; a.gridH = h
                a.heat = (0..<h).flatMap { y in
                    (0..<w).map { x in base.advanced(by: y * row).assumingMemoryBound(to: Float.self)[x] }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        }
        a.objects = (objectness.results?.first?.salientObjects ?? []).map { flip($0.boundingBox) }
        a.faces = (faces.results ?? []).map { flip($0.boundingBox) }
        a.text = (text.results ?? []).filter { ($0.topCandidates(1).first?.string.count ?? 0) >= 2 }.map { flip($0.boundingBox) }
        return a
    }

    // MARK: Planning

    /// Choose the square for an image of `width × height` given its analysis.
    public func plan(width: Int, height: Int, analysis a: Analysis) -> Plan {
        let side = min(width, height)
        let horizontal = width >= height
        let travel = max(width, height) - side   // pixels the window can slide
        if travel <= 2 {
            return Plan(mode: .crop, x: (width - side) / 2, y: (height - side) / 2, side: side, sourceWidth: width, sourceHeight: height, textCut: 0)
        }
        let long = Double(max(width, height)), frac = Double(side) / long   // window size along the long axis, normalized

        // Saliency mass along the long axis (sum over the short axis), normalized to sum 1.
        var profile: [Double] = []
        if a.gridW > 0, a.gridH > 0 {
            let n = horizontal ? a.gridW : a.gridH
            profile = (0..<n).map { i in
                (0..<(horizontal ? a.gridH : a.gridW)).reduce(0.0) { s, j in
                    s + Double(horizontal ? a.heat[j * a.gridW + i] : a.heat[i * a.gridW + j])
                }
            }
            let total = profile.reduce(0, +)
            if total > 0 { profile = profile.map { $0 / total } } else { profile = [] }
        }
        func along(_ r: CGRect) -> (Double, Double) { horizontal ? (Double(r.minX), Double(r.maxX)) : (Double(r.minY), Double(r.maxY)) }
        func coverage(_ lo: Double, _ hi: Double, _ r: CGRect) -> Double {
            let (a0, a1) = along(r)
            guard a1 > a0 else { return 0 }
            return max(0, min(hi, a1) - max(lo, a0)) / (a1 - a0)
        }

        var best: (score: Double, start: Double, cut: Double)?
        let steps = 48
        for k in 0...steps {
            let start = (1 - frac) * Double(k) / Double(steps)
            let lo = start, hi = start + frac
            var score = 0.0
            if !profile.isEmpty {
                let n = Double(profile.count)
                var mass = 0.0
                for (i, p) in profile.enumerated() {
                    let c0 = Double(i) / n, c1 = Double(i + 1) / n
                    mass += p * max(0, min(hi, c1) - max(lo, c0)) * n
                }
                score += 2 * mass
            }
            for o in a.objects { score += 0.6 * coverage(lo, hi, o) * min(1, Double(o.width * o.height) * 4) }
            for f in a.faces {
                let c = coverage(lo, hi, f)
                score += c >= 0.999 ? 1.0 : (c > 0 ? -1.5 * (1 - c) : 0)   // never slice a face
            }
            var cut = 0.0
            for t in a.text {
                let c = coverage(lo, hi, t)
                if c > 0.02, c < 0.98 {
                    let size = min(1.0, 0.35 + Double(horizontal ? t.height : t.width) * 12)   // headlines matter more
                    cut += size * min(1, (1 - c) * 3)
                }
            }
            score -= 1.2 * cut
            score -= 0.25 * abs(start + frac / 2 - 0.5)   // gentle centre prior
            if best == nil || score > best!.score + 1e-9 { best = (score, start, cut) }
        }
        let b = best!
        let aspect = long / Double(side)
        if b.cut > fitThreshold, aspect <= 2.2 {
            return Plan(mode: .fit, x: 0, y: 0, side: max(width, height), sourceWidth: width, sourceHeight: height, textCut: b.cut)
        }
        let offset = Int((b.start * long).rounded())
        let clamped = min(max(0, offset), travel)
        return Plan(mode: .crop, x: horizontal ? clamped : 0, y: horizontal ? 0 : clamped, side: side,
                    sourceWidth: width, sourceHeight: height, textCut: b.cut)
    }

    // MARK: Rendering

    public func outputSize(for plan: Plan) -> Int {
        let s = plan.mode == .fit ? max(plan.sourceWidth, plan.sourceHeight) : plan.side
        return max(minimumOutputSide, min(outputSide, s))
    }

    /// The square image for a plan.
    public func render(_ image: CGImage, plan: Plan) -> CGImage? {
        let out = outputSize(for: plan)
        guard let ctx = ArtImage.context(out, out) else { return nil }
        ctx.interpolationQuality = .high
        switch plan.mode {
        case .crop:
            guard let cropped = image.cropping(to: CGRect(x: plan.x, y: plan.y, width: plan.side, height: plan.side)) else { return nil }
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: out, height: out))
        case .fit:
            // Fill: the image scaled to cover, blurred and dimmed; then the whole image centred on top.
            let w = Double(image.width), h = Double(image.height), d = Double(out)
            let cover = d / min(w, h), fit = d / max(w, h)
            let ci = CIImage(cgImage: image).transformed(by: .init(scaleX: cover, y: cover))
            let blurred = ci.clampedToExtent().applyingGaussianBlur(sigma: d / 40)
                .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.18, kCIInputSaturationKey: 0.8])
            let cx = (w * cover - d) / 2, cy = (h * cover - d) / 2
            if let bg = CIContext().createCGImage(blurred, from: CGRect(x: cx, y: cy, width: d, height: d)) {
                ctx.draw(bg, in: CGRect(x: 0, y: 0, width: d, height: d))
            }
            let fw = w * fit, fh = h * fit
            ctx.draw(image, in: CGRect(x: (d - fw) / 2, y: (d - fh) / 2, width: fw, height: fh))
        }
        return ctx.makeImage()
    }

    /// Decode, analyze, plan and render: JPEG bytes and the plan used.
    public func square(_ data: Data, mode: Mode? = nil) throws -> (jpeg: Data, plan: Plan) {
        guard let image = ArtImage.decode(data) else { throw ImageDecodeError.undecodable }
        return try square(image, mode: mode)
    }

    /// Analyze, plan and render. Blocks the calling thread inside Vision. Async code uses the `async` overload.
    public func square(_ image: CGImage, mode: Mode? = nil) throws -> (jpeg: Data, plan: Plan) {
        guard min(image.width, image.height) >= minimumSourceSide else {
            throw ImageDecodeError.tooSmall(width: image.width, height: image.height)
        }
        // Analyse a small copy: saliency maps are 68×68 anyway, and text boxes are normalized.
        let small = Self.downscaled(image, maxSide: 1024) ?? image
        var p = plan(width: image.width, height: image.height, analysis: Self.analyze(small))
        if mode == .fit { p = Plan(mode: .fit, x: 0, y: 0, side: max(image.width, image.height), sourceWidth: image.width, sourceHeight: image.height, textCut: p.textCut) }
        if mode == .crop, p.mode == .fit {
            var cropOnly = self; cropOnly.fitThreshold = .infinity
            p = cropOnly.plan(width: image.width, height: image.height, analysis: Self.analyze(small))
        }
        guard let rendered = render(image, plan: p) else { throw ImageDecodeError.encodeFailed }
        return (try ArtImage.jpeg(rendered, maxBytes: maxBytes), p)
    }

    /// Serial queues outside the Swift concurrency pool where async callers' crops run, at most one per queue
    /// at a time. Vision's `perform` blocks its thread until Vision's own work is done, and that work can need
    /// a thread from the cooperative pool. If crops block every pool thread, none can finish.
    /// Here a crop blocks one of these threads while its caller suspends.
    private static let queues: [DispatchQueue] = (0..<max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))).map {
        DispatchQueue(label: "AutoEditChapterArt.SquareCropper.\($0)")
    }
    private static let nextQueue = OSAllocatedUnfairLock(initialState: 0)

    /// `square(_:mode:)` for async code: the same result, made on one of `queues` while the caller suspends.
    public func square(_ image: CGImage, mode: Mode? = nil) async throws -> (jpeg: Data, plan: Plan) {
        let queue = Self.nextQueue.withLock { i in
            defer { i = (i + 1) % Self.queues.count }
            return Self.queues[i]
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try self.square(image, mode: mode) }) }
        }
    }

    /// A hand-chosen region of `image` (source pixels, top-left origin), e.g. from the crop sheet.
    /// A square region is cropped as is; any other shape is fitted whole on a blurred square.
    /// The region is clamped to the image; regions under `minimumHandCropSide` are rejected.
    public func square(_ image: CGImage, region: CGRect) throws -> (jpeg: Data, plan: Plan) {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let r = region.integral.intersection(bounds)
        guard !r.isNull, min(r.width, r.height) >= Double(Self.minimumHandCropSide) else {
            throw ImageDecodeError.tooSmall(width: Int(max(0, r.width)), height: Int(max(0, r.height)))
        }
        if abs(r.width - r.height) <= 1 {
            let side = Int(min(r.width, r.height))
            let p = Plan(mode: .crop, x: Int(r.minX), y: Int(r.minY), side: side,
                         sourceWidth: image.width, sourceHeight: image.height, textCut: 0)
            guard let rendered = render(image, plan: p) else { throw ImageDecodeError.encodeFailed }
            return (try ArtImage.jpeg(rendered, maxBytes: maxBytes), p)
        }
        guard let cropped = image.cropping(to: r) else { throw ImageDecodeError.encodeFailed }
        let p = Plan(mode: .fit, x: 0, y: 0, side: max(cropped.width, cropped.height),
                     sourceWidth: cropped.width, sourceHeight: cropped.height, textCut: 0)
        guard let rendered = render(cropped, plan: p) else { throw ImageDecodeError.encodeFailed }
        return (try ArtImage.jpeg(rendered, maxBytes: maxBytes), p)
    }

    /// Hand crops smaller than this (source pixels) are refused: they'd be blurry at 600 px.
    public static let minimumHandCropSide = 120

    static func downscaled(_ image: CGImage, maxSide: Int) -> CGImage? {
        let long = max(image.width, image.height)
        guard long > maxSide else { return image }
        let s = Double(maxSide) / Double(long)
        let w = max(1, Int(Double(image.width) * s)), h = max(1, Int(Double(image.height) * s))
        guard let ctx = ArtImage.context(w, h) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}
