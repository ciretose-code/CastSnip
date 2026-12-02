import CoreGraphics
import Foundation
import Vision

/// Image similarity for deduplicating candidates and for evaluating against the show's published art.
public enum ImageSimilarity {
    /// 64-bit difference hash of a 9×8 grayscale thumbnail (robust to rescaling and JPEG).
    public static func dHash(_ image: CGImage) -> UInt64 {
        let w = 9, h = 8
        var pixels = [UInt8](repeating: 0, count: w * h)
        pixels.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var hash: UInt64 = 0
        for y in 0..<h {
            for x in 0..<(w - 1) {
                hash <<= 1
                if pixels[y * w + x] > pixels[y * w + x + 1] { hash |= 1 }
            }
        }
        return hash
    }

    public static func hamming(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }

    /// Vision feature print (scene embedding) for perceptual distance.
    public static func featurePrint(_ image: CGImage) -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        request.imageCropAndScaleOption = .scaleFill
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return request.results?.first
    }

    /// Feature-print distance (smaller is more similar), or `nil` if either print failed.
    public static func distance(_ a: VNFeaturePrintObservation?, _ b: VNFeaturePrintObservation?) -> Double? {
        guard let a, let b else { return nil }
        var d: Float = 0
        do { try a.computeDistance(&d, to: b) } catch { return nil }
        return Double(d)
    }

    /// Centre square of an image (for comparing a crop with a differently-shaped original).
    public static func centreSquare(_ image: CGImage) -> CGImage? {
        let s = min(image.width, image.height)
        return image.cropping(to: CGRect(x: (image.width - s) / 2, y: (image.height - s) / 2, width: s, height: s))
    }

    /// Grayscale pixels of an image scaled so its long side is `longSide` (row-major, top row first).
    static func gray(_ image: CGImage, longSide: Int) -> (pixels: [Float], w: Int, h: Int) {
        let scale = Double(longSide) / Double(max(image.width, image.height))
        let w = max(1, Int((Double(image.width) * scale).rounded())), h = max(1, Int((Double(image.height) * scale).rounded()))
        var bytes = [UInt8](repeating: 0, count: w * h)
        bytes.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return (bytes.map { Float($0) / 255 }, w, h)
    }

    /// Where `reference` (a hand crop, a rescaled copy, or a different crop of the same photo) best
    /// appears in `image`: the best normalized cross-correlation of a 24×24 thumbnail over windows of
    /// the reference's aspect ratio at several scales, and that window in normalized top-left
    /// coordinates. Windows may hang up to a third off the image (publishers re-crop share images, so
    /// a screenshot of the article's copy can extend past the og:image); only the overlapping cells
    /// count, and at least 60% must overlap. ≥ 0.85 is the same picture.
    public static func containment(_ reference: CGImage, in image: CGImage) -> (score: Double, rect: CGRect) {
        let n = 24
        let ref = gray(reference, longSide: 256)
        let refThumb = cells(ref.pixels, w: ref.w, h: ref.h, x: 0, y: 0, ww: Double(ref.w), wh: Double(ref.h), n: n)
        let img = gray(image, longSide: 256)
        let W = img.w, H = img.h
        var integral = [Double](repeating: 0, count: (W + 1) * (H + 1))
        for y in 0..<H {
            var row = 0.0
            for x in 0..<W {
                row += Double(img.pixels[y * W + x])
                integral[(y + 1) * (W + 1) + x + 1] = integral[y * (W + 1) + x + 1] + row
            }
        }
        /// Mean of a cell, or nil when the cell lies (mostly) outside the image.
        func mean(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> Float? {
            let cx = (x0 + x1) / 2, cy = (y0 + y1) / 2
            guard cx >= 0, cy >= 0, cx < Double(W), cy < Double(H) else { return nil }
            let a = max(0, min(W - 1, Int(x0.rounded()))), b = max(0, min(H - 1, Int(y0.rounded())))
            let c = max(a + 1, min(W, Int(x1.rounded()))), d = max(b + 1, min(H, Int(y1.rounded())))
            let sum = integral[d * (W + 1) + c] - integral[b * (W + 1) + c] - integral[d * (W + 1) + a] + integral[b * (W + 1) + a]
            return Float(sum / Double((c - a) * (d - b)))
        }
        let aspect = Double(reference.width) / Double(reference.height)
        var fullW = Double(W), fullH = fullW / aspect
        if fullH > Double(H) { fullH = Double(H); fullW = fullH * aspect }
        var best = (score: -1.0, rect: CGRect.zero)
        var a = [Float](), b = [Float]()
        a.reserveCapacity(n * n); b.reserveCapacity(n * n)
        for s in [1.3, 1.15, 1.0, 0.9, 0.8, 0.7, 0.6, 0.52, 0.45, 0.38, 0.32] {
            let ww = fullW * s, wh = fullH * s
            guard ww >= 12, wh >= 12 else { continue }
            let stepX = max(1.5, ww * 0.03), stepY = max(1.5, wh * 0.03)
            var y = -wh / 3
            while y + wh * 2 / 3 <= Double(H) + 0.5 {
                var x = -ww / 3
                while x + ww * 2 / 3 <= Double(W) + 0.5 {
                    a.removeAll(keepingCapacity: true); b.removeAll(keepingCapacity: true)
                    for cy in 0..<n {
                        for cx in 0..<n {
                            if let m = mean(x + ww * Double(cx) / Double(n), y + wh * Double(cy) / Double(n),
                                            x + ww * Double(cx + 1) / Double(n), y + wh * Double(cy + 1) / Double(n)) {
                                a.append(refThumb[cy * n + cx]); b.append(m)
                            }
                        }
                    }
                    if a.count * 10 >= n * n * 6 {
                        let score = ncc(a, b)
                        if score > best.score {
                            best = (score, CGRect(x: x / Double(W), y: y / Double(H), width: ww / Double(W), height: wh / Double(H)))
                        }
                    }
                    x += stepX
                }
                y += stepY
            }
        }
        return best
    }

    static func cells(_ p: [Float], w: Int, h: Int, x: Double, y: Double, ww: Double, wh: Double, n: Int) -> [Float] {
        var out = [Float](repeating: 0, count: n * n)
        for cy in 0..<n {
            for cx in 0..<n {
                let x0 = Int(x + ww * Double(cx) / Double(n)), x1 = max(x0 + 1, Int(x + ww * Double(cx + 1) / Double(n)))
                let y0 = Int(y + wh * Double(cy) / Double(n)), y1 = max(y0 + 1, Int(y + wh * Double(cy + 1) / Double(n)))
                var sum: Float = 0, count: Float = 0
                for yy in y0..<min(y1, h) { for xx in x0..<min(x1, w) { sum += p[yy * w + xx]; count += 1 } }
                out[cy * n + cx] = count > 0 ? sum / count : 0
            }
        }
        return out
    }

    /// Normalized cross-correlation of two equal-length vectors (-1…1; 0 when either is flat).
    static func ncc(_ a: [Float], _ b: [Float]) -> Double {
        let n = Float(a.count)
        let ma = a.reduce(0, +) / n, mb = b.reduce(0, +) / n
        var num: Float = 0, da: Float = 0, db: Float = 0
        for i in 0..<a.count {
            let x = a[i] - ma, y = b[i] - mb
            num += x * y; da += x * x; db += y * y
        }
        guard da > 1e-6, db > 1e-6 else { return 0 }
        return Double(num / (da.squareRoot() * db.squareRoot()))
    }
}
