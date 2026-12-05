//
//  WorkflowDiagramTests.swift
//  CastSnipTests
//
//  Geometry of the start screen's merge graphic and the placeholder waveform.
//

import CoreGraphics
import SwiftUI
import Testing
@testable import CastSnip

struct WorkflowDiagramTests {
    @Test func mergeJoinsAtRightMiddle() {
        let rect = CGRect(x: 0, y: 0, width: 84, height: 220)
        #expect(MergeShape.joinPoint(in: rect) == CGPoint(x: 84, y: 110))
    }

    @Test func mergePathStaysInsideItsRect() {
        let rect = CGRect(x: 0, y: 0, width: 84, height: 220)
        let bounds = MergeShape().path(in: rect).boundingRect
        #expect(rect.insetBy(dx: -0.5, dy: -0.5).contains(bounds))
        #expect(!bounds.isEmpty)
    }

    @Test func verticalMergeJoinsAtBottomMiddle() {
        let rect = CGRect(x: 0, y: 0, width: 400, height: 70)
        #expect(VerticalMergeShape.joinPoint(in: rect) == CGPoint(x: 200, y: 70))
    }

    @Test func verticalMergePathStaysInsideItsRect() {
        let rect = CGRect(x: 0, y: 0, width: 400, height: 70)
        let bounds = VerticalMergeShape().path(in: rect).boundingRect
        #expect(rect.insetBy(dx: -0.5, dy: -0.5).contains(bounds))
    }

    @Test func waveformIsDeterministicAndNormalized() {
        let bars = PlaceholderWaveform.bars(seed: 3, count: 40)
        #expect(bars.count == 40)
        #expect(bars.allSatisfy { (0...1).contains($0) })
        #expect(bars == PlaceholderWaveform.bars(seed: 3, count: 40))
        #expect(bars != PlaceholderWaveform.bars(seed: 4, count: 40))
    }
}
