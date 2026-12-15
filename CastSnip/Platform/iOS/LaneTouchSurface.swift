//
//  LaneTouchSurface.swift
//  CastSnip (iPad)
//
//  Touch handling over the multitrack editor's track lanes, through the shared lane controller.
//

#if os(iOS)
import AutoEditKit
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

struct LaneTouchLayer: UIViewRepresentable {
    let model: MultitrackEditorModel
    let width: CGFloat
    let rulerHeight: CGFloat
    let laneHeight: CGFloat

    func makeUIView(context: Context) -> LaneTouchSurface { LaneTouchSurface() }
    func updateUIView(_ view: LaneTouchSurface, context: Context) {
        view.configure(model: model, geometry: .init(width: width, rulerHeight: rulerHeight, laneHeight: laneHeight))
    }
}

final class LaneTouchSurface: UIView {
    /// A tap as read when the finger landed: its place on the displayed timeline and what was under it.
    struct Press {
        fileprivate let lanes: LaneInteractionController, display: Double, y: CGFloat, chapterID, clipID, editID: UUID?
    }
    /// Reads the press at finger-down and keeps it through any wait for a double-tap.
    private final class TapRecognizer: UITapGestureRecognizer {
        private(set) var hit: Press?
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            if hit == nil, let first = touches.first { hit = (view as? LaneTouchSurface)?.capturePress(at: first.location(in: view)) }
            super.touchesBegan(touches, with: event)
        }
        override func reset() { super.reset(); hit = nil }
    }

    private enum Touch { case idle, pending(CGPoint, LaneInteractionController.Grab), dragging(Double), panning(CGFloat) }
    private var lanes: LaneInteractionController?
    private var touch = Touch.idle
    private let drag = UIPanGestureRecognizer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        let doubleTap = TapRecognizer(target: self, action: #selector(handleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        let tap = TapRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.require(toFail: doubleTap)
        drag.addTarget(self, action: #selector(handleDrag(_:)))
        drag.maximumNumberOfTouches = 1
        drag.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        drag.allowedScrollTypesMask = []
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(handleScroll(_:)))
        scroll.allowedTouchTypes = []
        scroll.allowedScrollTypesMask = .all   // trackpad and mouse-wheel scrolling
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        for g: UIGestureRecognizer in [doubleTap, tap, drag, scroll, pinch] { addGestureRecognizer(g) }
    }
    required init?(coder: NSCoder) { return nil }

    /// Keep one controller per model, so a drag under way survives a redraw, and refresh its geometry.
    func configure(model: MultitrackEditorModel, geometry: LaneInteractionController.Geometry) {
        if let lanes, lanes.model === model { lanes.geometry = geometry; return }
        lanes = LaneInteractionController(model: model, geometry: geometry, reach: .touch)
        touch = .idle
    }

    /// The pan reports a finger only once it has moved, so a landing is read here, unless a drag or pan is under way.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if drag.state == .possible, let first = touches.first { touchBegan(at: first.location(in: self)) }
    }

    @objc private func handleTap(_ g: TapRecognizer) { if let hit = g.hit { press(hit, count: g.numberOfTapsRequired) } }
    @objc private func handleDrag(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began, .changed: touchMoved(to: g.location(in: self))
        case .ended: touchEnded(at: g.location(in: self))
        case .cancelled, .failed: touchCancelled(at: g.location(in: self))
        default: break
        }
    }
    @objc private func handleScroll(_ g: UIPanGestureRecognizer) {
        scrolled(by: g.translation(in: self))
        g.setTranslation(.zero, in: self)
    }
    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        guard let lanes, g.state == .began || g.state == .changed else { return }
        lanes.model.zoom(by: Double(g.scale), around: lanes.time(g.location(in: self).x))
        g.scale = 1   // incremental, as the Mac's magnification is
    }

    /// What a finger landing at `p` would drag: what is selected, or a chapter by its flag. Anything else pans.
    func dragTarget(at p: CGPoint) -> LaneInteractionController.Grab? {
        guard let lanes, let grab = lanes.grab(at: p) else { return nil }
        switch grab {
        case .handle, .selection: return grab
        case .chapter: return p.y < lanes.geometry.rulerHeight ? grab : nil
        case .clip(let id, _): return id == lanes.model.selectedMoveID ? grab : nil
        }
    }
    func touchBegan(at p: CGPoint) { touch = dragTarget(at: p).map { Touch.pending(p, $0) } ?? .panning(p.x) }

    /// The finger moved to `p`. A drag begins only past the slop, and only on what the finger landed on.
    func touchMoved(to p: CGPoint) {
        guard let lanes else { return }
        let t = lanes.time(p.x)
        switch touch {
        case .pending(let start, let landed):
            guard abs(p.x - start.x) > lanes.reach.slop else { return }
            guard sameTarget(landed, dragTarget(at: start)) else { touch = .idle; return }
            lanes.begin(at: start, bothTracks: false)
        case .dragging(let last):
            guard t != last else { return }   // the display time the last move used: nothing new to apply
        case .panning(let x):
            pan(byPoints: p.x - x)
            touch = .panning(p.x)
            return
        case .idle: return
        }
        touch = .dragging(t)
        lanes.move(to: p)
    }
    private func sameTarget(_ a: LaneInteractionController.Grab, _ b: LaneInteractionController.Grab?) -> Bool {
        if case .clip(let landed, _) = a, case .clip(let now, _)? = b { return landed == now }   // its offset follows the view
        return a == b
    }

    /// The finger lifted at `p` (movement since the last event is consumed first), or the touch was taken
    /// away (a drag under way is kept where it is).
    func touchEnded(at p: CGPoint) {
        touchMoved(to: p)
        if case .dragging = touch { lanes?.end(at: p, count: 1) }
        touch = .idle
    }
    func touchCancelled(at p: CGPoint) {
        if case .dragging = touch { lanes?.cancel(at: p) }
        touch = .idle
    }

    /// A trackpad or mouse-wheel scroll of `d` points pans along its larger axis, as on the Mac.
    func scrolled(by d: CGPoint) { pan(byPoints: abs(d.x) > abs(d.y) ? d.x : d.y) }
    private func pan(byPoints dx: CGFloat) {
        guard let lanes, dx != 0 else { return }
        lanes.model.pan(by: -Double(dx / max(1, lanes.geometry.width)) * lanes.model.viewDuration)
    }

    func capturePress(at p: CGPoint) -> Press? {
        guard let lanes, let plan = lanes.model.plan else { return nil }
        let model = lanes.model, display = lanes.time(p.x)
        let o = model.outputFrame(ofDisplay: display), f = model.frame(model.sourceTime(display))
        let clip = plan.moves.last { $0.track == lanes.lane(p.y) && o >= plan.destination($0) && o < plan.destination($0) + $0.lengthFrames }
        let edit = plan.edits.last { model.showsEdit($0) && f >= $0.startFrame && f < $0.endFrame && lanes.edit($0, coversLaneAt: p.y) }
        return Press(lanes: lanes, display: display, y: p.y, chapterID: lanes.chapterHit(p)?.id, clipID: clip?.id, editID: edit?.id)
    }
    /// Act on a press as it was read: a chapter wins, then a moved clip, then (double-tap only) an edit to replay.
    func press(_ press: Press, count: Int) {
        guard let lanes, lanes === press.lanes, let plan = lanes.model.plan else { return }
        let model = lanes.model
        if let id = press.chapterID {
            guard model.visibleChapters.contains(where: { $0.id == id }) else { return }   // hidden since: its chip stays off
            model.rangeSelection = nil
            model.selectChapter(id, audition: count >= 2)
        } else if let id = press.clipID {
            guard let clip = plan.moves.first(where: { $0.id == id }) else { return }
            model.selectedEditID = nil
            model.selectedMoveID = id
            if count >= 2 { model.auditionMove(clip) }
        } else if let id = press.editID, count >= 2 {
            model.rangeSelection = nil
            model.replay(id)
        } else {   // the controller's own tap, at the press's time wherever the view is now
            lanes.tap(at: CGPoint(x: lanes.xFor(press.display), y: press.y), count: count)
        }
    }
}
#endif
