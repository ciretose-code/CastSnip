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

    private func renderer(for model: WaveformDetailModel) -> WaveformDetailRenderer {
        let renderer = WaveformDetailRenderer { target, selector in
            #if os(macOS)
            NSScreen.main!.displayLink(target: target, selector: selector)
            #else
            CADisplayLink(target: target, selector: selector)
            #endif
        }
        renderer.layout(bounds: CGRect(x: 0, y: 0, width: 1000, height: 80))
        renderer.applyModel(model)
        return renderer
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
        let r = renderer(for: model(markers: [a]))
        #expect(r.marker(nearX: 200, grabDistance: 6)?.id == a.id)
        r.applyOptimisticMarkerTime(a.id, time: 104)
        #expect(r.model.markers.first?.time == 104)
        #expect(r.marker(nearX: 400, grabDistance: 6)?.id == a.id)
        #expect(r.time(atX: 1000) == 110)
    }

    @Test func anOffCentreGrabKeepsTheMarkerUntilTheFingerMovesSideways() throws {
        let a = WaveformView.Marker(time: 102)            // x = 200
        let r = renderer(for: model(markers: [a]))

        // Touch 20 pt right of the boundary, inside the touch grab distance.
        #expect(r.beginMarkerDrag(nearX: 220, grabDistance: WaveformDetailHitTest.touchGrabDistance) == a.id)
        #expect(r.dragMarkerID == a.id)

        #expect(r.markerDragTime(atX: 220) == nil)
        // Moving 50 pt right or 30 pt left of the grab point shifts the boundary by 0.5 s or -0.3 s.
        #expect(abs(try #require(r.markerDragTime(atX: 270)) - 102.5) < 1e-9)
        #expect(abs(try #require(r.markerDragTime(atX: 190)) - 101.7) < 1e-9)
        // A grab on the left side also measures movement from the touch start.
        #expect(r.beginMarkerDrag(nearX: 185, grabDistance: WaveformDetailHitTest.touchGrabDistance) == a.id)
        #expect(abs(try #require(r.markerDragTime(atX: 235)) - 102.5) < 1e-9)
    }

    @Test func aMarkerDragUsesItsStartingGeometryAfterPlaybackPages() throws {
        let marker = WaveformView.Marker(time: 102)
        var m = model(markers: [marker])
        let r = renderer(for: m)
        #expect(r.beginMarkerDrag(nearX: 220, grabDistance: WaveformDetailHitTest.touchGrabDistance) == marker.id)

        m.viewportStart = 109
        r.applyModel(m)
        #expect(r.markerDragTime(atX: 220) == nil)
        #expect(abs(try #require(r.markerDragTime(atX: 270)) - 102.5) < 1e-9)

        m.viewportDuration = 20
        r.applyModel(m)
        #expect(abs(try #require(r.markerDragTime(atX: 320)) - 103) < 1e-9)
        #expect(r.markerDragTime(atX: 1200) == 110)
    }

    @Test func aVerticalGrabSendsNoTimeForACloselySpacedBoundary() throws {
        let marker = WaveformView.Marker(time: 0.5)
        var m = model(markers: [WaveformView.Marker(time: 0, isLocked: true), marker, WaveformView.Marker(time: 5)])
        m.viewportStart = 0
        let r = renderer(for: m)

        #expect(r.beginMarkerDrag(nearX: 70, grabDistance: WaveformDetailHitTest.touchGrabDistance) == marker.id)
        #expect(r.markerDragTime(atX: 70) == nil)
        #expect(r.markerDragTime(atX: 70) == nil)
        #expect(abs(try #require(r.markerDragTime(atX: 80)) - 0.6) < 1e-9)
        #expect(r.markerDragTime(atX: 80) == nil)
        #expect(r.markerDragTime(atX: 70) == 0.5)
    }

    @Test func beginMarkerDragOutOfReachClearsTheDrag() {
        let a = WaveformView.Marker(time: 102)
        let r = renderer(for: model(markers: [a]))
        r.beginMarkerDrag(nearX: 210, grabDistance: WaveformDetailHitTest.touchGrabDistance)
        #expect(r.beginMarkerDrag(nearX: 500, grabDistance: WaveformDetailHitTest.touchGrabDistance) == nil)
        #expect(r.dragMarkerID == nil)
        #expect(r.markerDragTime(atX: 220) == nil)
    }
}
