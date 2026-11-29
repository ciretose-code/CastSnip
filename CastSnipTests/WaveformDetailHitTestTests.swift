//
//  WaveformDetailHitTestTests.swift
//  CastSnipTests
//
//  The detail waveform's hit-testing, shared by the Mac's mouse view and the iPad's touch view.
//

import Foundation
import SwiftUI
import Testing
@testable import CastSnip

@MainActor
struct WaveformDetailHitTestTests {
    private func model(markers: [WaveformView.Marker]) -> WaveformDetailModel {
        var m = WaveformDetailModel.empty
        m.viewportStart = 100
        m.viewportDuration = 10
        m.audioDuration = 600
        m.markers = markers
        return m
    }

    @Test func timeFollowsTheVisibleWindow() throws {
        let m = model(markers: [])
        #expect(try #require(WaveformDetailHitTest.time(atX: 0, width: 1000, model: m)) == 100)
        #expect(abs(try #require(WaveformDetailHitTest.time(atX: 500, width: 1000, model: m)) - 105) < 1e-9)
        #expect(abs(try #require(WaveformDetailHitTest.time(atX: 1000, width: 1000, model: m)) - 110) < 1e-9)
    }

    @Test func grabsTheNearestUnlockedVisibleMarkerWithinReach() {
        let a = WaveformView.Marker(time: 102)            // x = 200
        let b = WaveformView.Marker(time: 102.15)         // x = 215
        let locked = WaveformView.Marker(time: 105, isLocked: true)
        let offscreen = WaveformView.Marker(time: 50)
        let m = model(markers: [a, b, locked, offscreen])

        // mouse: 6 pt
        #expect(WaveformDetailHitTest.marker(nearX: 204, width: 1000, model: m, grabDistance: WaveformDetailHitTest.mouseGrabDistance)?.id == a.id)
        #expect(WaveformDetailHitTest.marker(nearX: 213, width: 1000, model: m, grabDistance: WaveformDetailHitTest.mouseGrabDistance)?.id == b.id)
        #expect(WaveformDetailHitTest.marker(nearX: 230, width: 1000, model: m, grabDistance: WaveformDetailHitTest.mouseGrabDistance) == nil)
        // touch reaches farther
        #expect(WaveformDetailHitTest.marker(nearX: 230, width: 1000, model: m, grabDistance: WaveformDetailHitTest.touchGrabDistance)?.id == b.id)
        // locked and off-screen boundaries can't be grabbed
        #expect(WaveformDetailHitTest.marker(nearX: 500, width: 1000, model: m, grabDistance: 40) == nil)
        #expect(WaveformDetailHitTest.marker(nearX: 0, width: 1000, model: m, grabDistance: 40) == nil)
        #expect(WaveformDetailHitTest.marker(nearX: 200, width: 0, model: m, grabDistance: 40) == nil)
    }

    @Test func rendererDragsAMarkerOptimistically() {
        let a = WaveformView.Marker(time: 102)
        let r = WaveformDetailRenderer { target, selector in
            #if os(macOS)
            NSScreen.main!.displayLink(target: target, selector: selector)
            #else
            CADisplayLink(target: target, selector: selector)
            #endif
        }
        r.layout(bounds: CGRect(x: 0, y: 0, width: 1000, height: 80))
        r.applyModel(model(markers: [a]))
        #expect(r.marker(nearX: 200, grabDistance: 6)?.id == a.id)
        r.applyOptimisticMarkerTime(a.id, time: 104)
        #expect(r.model.markers.first?.time == 104)
        #expect(r.marker(nearX: 400, grabDistance: 6)?.id == a.id)
        #expect(r.time(atX: 1000) == 110)
    }
}
