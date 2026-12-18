//
//  LaneLayerHelpersTests.swift
//  CastSnipTests
//
//  The pure span math behind TrackLanesView's mute wash and removed-time layers.
//

import CoreGraphics
import Testing
@testable import CastSnip

struct LaneLayerHelpersTests {
    @Test func mergedRangesJoinsOverlapsAndKeepsGaps() {
        let merged = TrackLanesView.mergedRanges([(30, 40), (0, 10), (5, 12), (12, 15)])
        #expect(merged.map { [$0.0, $0.1] } == [[0, 15], [30, 40]])
    }

    @Test func mutesSkipTimeACutCovers() {
        let removed: [(start: Int64, end: Int64)] = [(20, 30), (50, 60)]
        // straddles the first cut: the wash keeps only the parts outside it
        #expect(TrackLanesView.outsideRemoved(10, 40, removed: removed).map { [$0.0, $0.1] } == [[10, 20], [30, 40]])
        // spans both cuts
        #expect(TrackLanesView.outsideRemoved(0, 100, removed: removed).map { [$0.0, $0.1] } == [[0, 20], [30, 50], [60, 100]])
        // fully inside a cut: nothing left; clear of cuts: untouched
        #expect(TrackLanesView.outsideRemoved(22, 28, removed: removed).isEmpty)
        #expect(TrackLanesView.outsideRemoved(70, 80, removed: removed).map { [$0.0, $0.1] } == [[70, 80]])
    }
}
