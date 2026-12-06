//
//  WaveformDetailSurface.swift
//  CastSnip (Mac)
//
//  The Mac's detail waveform view: mouse (click to seek, drag a chapter edge, double-click
//  to add a chapter), scroll wheel / trackpad to pan, magnify to zoom, and the resize cursor
//  over a chapter edge. Drawing and hit-testing are shared with the iPad
//  (WaveformDetailRenderer).
//

import AppKit
import QuartzCore
import SwiftUI

struct WaveformDetailRepresentable: NSViewRepresentable {
    var model: WaveformDetailModel
    var onSeek: (TimeInterval) -> Void
    var onViewportPan: (TimeInterval) -> Void
    var onMarkerMove: (UUID, TimeInterval) -> Void
    var onMarkerMoveEnded: (UUID) -> Void
    var onAddChapter: (TimeInterval) -> Void
    var onZoom: (Double, TimeInterval?) -> Void

    func makeNSView(context: Context) -> WaveformDetailSurface {
        let view = WaveformDetailSurface()
        view.onSeek = onSeek
        view.onViewportPan = onViewportPan
        view.onMarkerMove = onMarkerMove
        view.onMarkerMoveEnded = onMarkerMoveEnded
        view.onAddChapter = onAddChapter
        view.onZoom = onZoom
        view.applyModel(model)
        return view
    }

    func updateNSView(_ nsView: WaveformDetailSurface, context: Context) {
        nsView.onSeek = onSeek
        nsView.onViewportPan = onViewportPan
        nsView.onMarkerMove = onMarkerMove
        nsView.onMarkerMoveEnded = onMarkerMoveEnded
        nsView.onAddChapter = onAddChapter
        nsView.onZoom = onZoom
        nsView.applyModel(model)
    }
}

final class WaveformDetailSurface: NSView {
    var onSeek: ((TimeInterval) -> Void)?
    var onViewportPan: ((TimeInterval) -> Void)?
    var onMarkerMove: ((UUID, TimeInterval) -> Void)?
    var onMarkerMoveEnded: ((UUID) -> Void)?
    var onAddChapter: ((TimeInterval) -> Void)?
    var onZoom: ((Double, TimeInterval?) -> Void)?

    private var renderer: WaveformDetailRenderer!
    private var dragModeDecided = false
    private let markerGrabDistance = WaveformDetailHitTest.mouseGrabDistance

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        renderer = WaveformDetailRenderer { [unowned self] target, selector in
            self.displayLink(target: target, selector: selector)
        }
        renderer.scaleProvider = { [unowned self] in
            self.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        }
        wantsLayer = true
        layer = renderer.rootLayer
    }

    deinit {
        MainActor.assumeIsolated { renderer.invalidate() }
    }

    override var isFlipped: Bool { true }

    // Arrow keys pan by 25% of the window, like the editor. The surface takes focus on click.
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        guard plain, event.keyCode == 123 || event.keyCode == 124 else {
            super.keyDown(with: event)
            return
        }
        let step = renderer.model.viewportDuration * ViewportMath.arrowPanFraction
        onViewportPan?(event.keyCode == 123 ? -step : step)
    }

    override func layout() {
        super.layout()
        renderer.layout(bounds: bounds)
    }

    func applyModel(_ newModel: WaveformDetailModel) {
        renderer.bounds = bounds
        renderer.applyModel(newModel)
    }

    // MARK: - Hit testing / gestures

    private func time(atX x: CGFloat) -> TimeInterval? {
        renderer.time(atX: x)
    }

    private func marker(nearX x: CGFloat) -> WaveformView.Marker? {
        renderer.marker(nearX: x, grabDistance: markerGrabDistance)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let loc = convert(event.locationInWindow, from: nil)
        dragModeDecided = false
        renderer.dragMarkerID = nil

        if event.clickCount >= 2 {
            if let t = time(atX: loc.x) {
                onAddChapter?(t)
            }
            return
        }

        if let marker = marker(nearX: loc.x) {
            dragModeDecided = true
            renderer.dragMarkerID = marker.id
        } else if let t = time(atX: loc.x) {
            onSeek?(t)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if !dragModeDecided {
            dragModeDecided = true
            renderer.dragMarkerID = marker(nearX: loc.x)?.id
        }
        guard let t = time(atX: loc.x) else { return }
        if let id = renderer.dragMarkerID {
            renderer.applyOptimisticMarkerTime(id, time: t)
            onMarkerMove?(id, t)
        } else {
            onSeek?(t)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let id = renderer.dragMarkerID {
            onMarkerMoveEnded?(id)
            renderer.requestBakeIfNeeded(force: true)
        }
        renderer.dragMarkerID = nil
        dragModeDecided = false
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            let anchor = time(atX: convert(event.locationInWindow, from: nil).x)
            onZoom?(ViewportMath.scrollZoomFactor(deltaY: Double(event.scrollingDeltaY)), anchor)
            return
        }
        guard let delta = ViewportMath.panDeltaSeconds(
            deltaX: Double(event.scrollingDeltaX),
            deltaY: Double(event.scrollingDeltaY),
            shift: event.modifierFlags.contains(.shift),
            preciseDeltas: event.hasPreciseScrollingDeltas,
            width: Double(bounds.width),
            viewportDuration: renderer.model.viewportDuration
        ) else { return }
        onViewportPan?(delta)
    }

    override func mouseMoved(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if marker(nearX: loc.x) != nil {
            NSCursor.resizeLeftRight.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    /// `magnification` is a per-event delta, so each event zooms by `1 + magnification`.
    override func magnify(with event: NSEvent) {
        let anchor = time(atX: convert(event.locationInWindow, from: nil).x)
        onZoom?(1 + Double(event.magnification), anchor)
    }
}
