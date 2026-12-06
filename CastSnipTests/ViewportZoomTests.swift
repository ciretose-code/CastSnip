import Foundation
import Testing
@testable import CastSnip

struct ViewportZoomTests {
    @Test func zoomInKeepsAnchorRatio() {
        let z = ViewportMath.zoomed(start: 100, duration: 30, factor: 2, anchor: 110, audioDuration: 600)
        #expect(z.duration == 15)
        // anchor was 1/3 across; still 1/3 across
        #expect(abs((110 - z.start) / z.duration - 1.0 / 3.0) < 1e-9)
    }

    @Test func zoomClampsToHalfSecondAndWholeFile() {
        #expect(ViewportMath.zoomed(start: 0, duration: 1, factor: 100, anchor: 0.5, audioDuration: 600).duration == 0.5)
        let out = ViewportMath.zoomed(start: 0, duration: 30, factor: 0.001, anchor: 10, audioDuration: 120)
        #expect(out.duration == 120)
        #expect(out.start == 0)
        #expect(ViewportMath.zoomed(start: 0, duration: 0.5, factor: 0.1, anchor: 0, audioDuration: 0.4).duration == 1)
    }

    @Test func zoomKeepsWindowInsideFile() {
        let z = ViewportMath.zoomed(start: 90, duration: 30, factor: 0.5, anchor: 119, audioDuration: 120)
        #expect(z.start + z.duration <= 120 + 1e-9)
        #expect(z.start >= 0)
    }

    @Test func fitIsWholeFile() {
        let f = ViewportMath.fitted(audioDuration: 300)
        #expect(f.start == 0 && f.duration == 300)
        #expect(ViewportMath.fitted(audioDuration: 0.2).duration == 1)
    }

    @Test func presetMatching() {
        let p: [TimeInterval] = [10, 20, 30, 45]
        #expect(ViewportMath.matchingPresetIndex(of: 30, in: p) == 2)
        #expect(ViewportMath.matchingPresetIndex(of: 31.2, in: p) == nil)
    }
}

struct WaveformColumnTests {
    @Test func symmetricColumnsTakeTheMaxPerColumn() {
        let cols = WaveformStripBaker.symmetricColumns(from: [0.1, 0.9, 0.2, 0.3], count: 2)
        #expect(cols == [-0.9, 0.9, -0.3, 0.3])
    }

    @Test func symmetricColumnsRepeatBucketsWhenZoomedIn() {
        let cols = WaveformStripBaker.symmetricColumns(from: [0.5], count: 4)
        #expect(cols.count == 8)
        #expect(cols.allSatisfy { abs($0) == 0.5 })
    }
}
