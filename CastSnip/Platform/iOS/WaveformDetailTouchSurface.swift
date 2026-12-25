//
//  WaveformDetailTouchSurface.swift
//  CastSnip (iPad)
//
//  The iPad's detail waveform view, over the same drawing and hit-testing as the Mac
//  (WaveformDetailRenderer):
//  - tap to seek; double-tap to add a chapter
//  - drag a chapter edge (a larger grab area than the mouse) to retime it; drag elsewhere to scrub
//  - two-finger pan, or a trackpad / mouse scroll, to move the window
//  - pinch to zoom
//  - pointer hover over a chapter edge shows a resize pointer
//

import SwiftUI
import UIKit

struct WaveformDetailRepresentable: UIViewRepresentable {
    var model: WaveformDetailModel
    var onSeek: (TimeInterval) -> Void
    var onViewportPan: (TimeInterval) -> Void
    var onMarkerMove: (UUID, TimeInterval) -> Void
    var onMarkerMoveEnded: (UUID) -> Void
    var onAddChapter: (TimeInterval) -> Void
    var onZoom: (Double, TimeInterval?) -> Void
    /// A tap, after its seek. A scrub doesn't call this.
    var onTap: (TimeInterval) -> Void = { _ in }

    func onTap(_ action: @escaping (TimeInterval) -> Void) -> Self {
        var copy = self
        copy.onTap = action
        return copy
    }

    func makeUIView(context: Context) -> WaveformDetailTouchSurface {
        let view = WaveformDetailTouchSurface()
        update(view)
        return view
    }

    func updateUIView(_ view: WaveformDetailTouchSurface, context: Context) {
        update(view)
    }

    private func update(_ view: WaveformDetailTouchSurface) {
        view.onSeek = onSeek
        view.onViewportPan = onViewportPan
        view.onMarkerMove = onMarkerMove
        view.onMarkerMoveEnded = onMarkerMoveEnded
        view.onAddChapter = onAddChapter
        view.onZoom = onZoom
        view.onTap = onTap
        view.applyModel(model)
    }
}

final class WaveformDetailTouchSurface: UIView, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
    var onSeek: ((TimeInterval) -> Void)?
    var onTap: ((TimeInterval) -> Void)?
    var onViewportPan: ((TimeInterval) -> Void)?
    var onMarkerMove: ((UUID, TimeInterval) -> Void)?
    var onMarkerMoveEnded: ((UUID) -> Void)?
    var onAddChapter: ((TimeInterval) -> Void)?
    var onZoom: ((Double, TimeInterval?) -> Void)?

    private var renderer: WaveformDetailRenderer!
    private let grabDistance = WaveformDetailHitTest.touchGrabDistance
    /// Two-finger / scroll pan: the last translation handed on (points).
    private var lastPanX: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        renderer = WaveformDetailRenderer { target, selector in
            CADisplayLink(target: target, selector: selector)
        }
        renderer.scaleProvider = { [unowned self] in
            self.window?.screen.scale ?? self.traitCollection.displayScale
        }
        layer.addSublayer(renderer.rootLayer)
        backgroundColor = .clear
        isMultipleTouchEnabled = true

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.require(toFail: doubleTap)
        addGestureRecognizer(tap)

        let drag = UIPanGestureRecognizer(target: self, action: #selector(handleDrag(_:)))
        drag.maximumNumberOfTouches = 1
        drag.allowedScrollTypesMask = []
        addGestureRecognizer(drag)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.allowedScrollTypesMask = .all   // trackpad and mouse scrolling with a Magic Keyboard
        pan.delegate = self
        addGestureRecognizer(pan)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)

        addInteraction(UIPointerInteraction(delegate: self))
    }

    deinit {
        MainActor.assumeIsolated { renderer.invalidate() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        renderer.rootLayer.frame = bounds
        renderer.layout(bounds: bounds)
    }

    func applyModel(_ newModel: WaveformDetailModel) {
        renderer.bounds = bounds
        renderer.applyModel(newModel)
    }

    // MARK: - Gestures

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        guard let t = renderer.time(atX: g.location(in: self).x) else { return }
        onSeek?(t)
        onTap?(t)
    }

    @objc private func handleDoubleTap(_ g: UITapGestureRecognizer) {
        if let t = renderer.time(atX: g.location(in: self).x) { onAddChapter?(t) }
    }

    /// A one-finger drag near a chapter edge retimes it only when the finger moves horizontally.
    /// A drag starting elsewhere scrubs.
    @objc private func handleDrag(_ g: UIPanGestureRecognizer) {
        let x = g.location(in: self).x
        switch g.state {
        case .began:
            let start = x - g.translation(in: self).x
            renderer.beginMarkerDrag(nearX: start, grabDistance: grabDistance)
            fallthrough
        case .changed:
            if let id = renderer.dragMarkerID {
                guard let t = renderer.markerDragTime(atX: x) else { return }
                renderer.applyOptimisticMarkerTime(id, time: t)
                onMarkerMove?(id, t)
            } else if let t = renderer.time(atX: x) {
                onSeek?(t)
            }
        case .ended, .cancelled, .failed:
            if let id = renderer.dragMarkerID {
                onMarkerMoveEnded?(id)
                renderer.dragMarkerID = nil
                renderer.requestBakeIfNeeded(force: true)
            }
        default:
            break
        }
    }

    /// Two fingers or a scroll: move the window (content follows the fingers).
    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            lastPanX = 0
        case .changed:
            let x = g.translation(in: self).x
            let dx = x - lastPanX
            lastPanX = x
            guard bounds.width > 0, renderer.model.viewportDuration > 0 else { return }
            let seconds = -Double(dx / bounds.width) * renderer.model.viewportDuration
            if seconds != 0 { onViewportPan?(seconds) }
        default:
            lastPanX = 0
        }
    }

    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        guard g.state == .began || g.state == .changed else { return }
        // incremental: scale / lastScale == 1 + magnification on the Mac
        let anchor = renderer.time(atX: g.location(in: self).x)
        onZoom?(Double(g.scale), anchor)
        g.scale = 1
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // pinch and two-finger pan together, like a map
        (g is UIPinchGestureRecognizer && other is UIPanGestureRecognizer)
            || (g is UIPanGestureRecognizer && other is UIPinchGestureRecognizer)
    }

    // MARK: - Pointer

    func pointerInteraction(_ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest,
                            defaultRegion: UIPointerRegion) -> UIPointerRegion? {
        let onEdge = renderer.marker(nearX: request.location.x, grabDistance: WaveformDetailHitTest.mouseGrabDistance + 2) != nil
        return UIPointerRegion(rect: bounds, identifier: onEdge ? "edge" : "wave")
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        guard (region.identifier as? String) == "edge" else { return nil }
        return UIPointerStyle(shape: .verticalBeam(length: bounds.height), constrainedAxes: .vertical)
    }
}
