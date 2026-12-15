//
//  LaneTouchSurface.swift
//  CastSnip (iPad)
//
//  Touch handling over the multitrack editor's track lanes, through the shared lane controller: taps,
//  one-finger drags of what is selected, one-finger and scroll panning, and pinch zoom.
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

/// What a one-finger drag does, from what the lane controller finds where the finger lands.
enum LaneTouchIntent: Equatable {
    case drag, pan
    static func resolve(grab: LaneInteractionController.Grab?, selectedMoveID: UUID?, inRuler: Bool) -> LaneTouchIntent {
        switch grab {
        case .handle?, .selection?: return .drag
        case .chapter?: return inRuler ? .drag : .pan
        case .clip(let id, _)?: return id == selectedMoveID ? .drag : .pan
        case nil: return .pan
        }
    }
}

/// What a tap does: a chapter under it wins, then a moved clip, then (double-tap only) an edit to replay.
enum LaneTouchPress: Equatable {
    case chapter(UUID), clip(UUID), replay(UUID), lanes
    static func target(chapter: UUID?, clip: UUID?, edit: UUID?, count: Int) -> LaneTouchPress {
        if let chapter { return .chapter(chapter) }
        if let clip { return .clip(clip) }
        if let edit, count >= 2 { return .replay(edit) }
        return .lanes
    }
}

final class LaneTouchSurface: UIView {
    struct Press {
        fileprivate let controller: LaneInteractionController
        fileprivate let hit: LaneInteractionController.TapHit
        fileprivate let chapterID, clipID: UUID?
    }

    /// Keep the landing hit with its recognizer through any delay for double-tap recognition.
    private final class TapRecognizer: UITapGestureRecognizer {
        private(set) var hit: Press?

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            if hit == nil, let surface = view as? LaneTouchSurface, let first = touches.first {
                hit = surface.capturePress(at: first.location(in: surface))
            }
            super.touchesBegan(touches, with: event)
        }

        override func reset() {
            super.reset()
            hit = nil
        }
    }

    private enum Touch {
        case idle, pending(CGPoint, LaneInteractionController.Grab), dragging(CGFloat), panning(CGFloat)
    }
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

    /// The pan reports a finger only once it has moved, so where it landed is read here. A touch that
    /// begins while a drag or pan is under way changes nothing.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if drag.state == .possible, let first = touches.first { touchBegan(at: first.location(in: self)) }
    }

    @objc private func handleTap(_ g: TapRecognizer) {
        if let hit = g.hit { press(hit, count: g.numberOfTapsRequired) }
    }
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

    /// A finger landed at `p`. What is under it decides what a drag from here does.
    func touchBegan(at p: CGPoint) {
        guard let lanes else { return }
        if let grab = eligibleGrab(at: p, using: lanes) { touch = .pending(p, grab) }
        else { touch = .panning(p.x) }
    }

    private func eligibleGrab(at p: CGPoint, using lanes: LaneInteractionController) -> LaneInteractionController.Grab? {
        let grab = lanes.grab(at: p)
        let intent = LaneTouchIntent.resolve(grab: grab, selectedMoveID: lanes.model.selectedMoveID,
                                             inRuler: p.y < lanes.geometry.rulerHeight)
        return intent == .drag ? grab : nil
    }

    private func sameTarget(_ original: LaneInteractionController.Grab, _ current: LaneInteractionController.Grab?) -> Bool {
        if case .clip(let originalID, _) = original, case .clip(let currentID, _)? = current {
            return originalID == currentID
        }
        return original == current
    }

    /// The finger moved to `p`. A drag begins only past the slop, so a tap never begins one.
    func touchMoved(to p: CGPoint) {
        guard let lanes else { return }
        switch touch {
        case .pending(let start, let original):
            guard abs(p.x - start.x) > lanes.reach.slop else { return }
            guard sameTarget(original, eligibleGrab(at: start, using: lanes)) else { touch = .idle; return }
            lanes.begin(at: start, bothTracks: false)
        case .dragging(let x):
            guard p.x != x else { return }
        case .panning(let x):
            guard p.x != x else { return }
            pan(byPoints: p.x - x)
            touch = .panning(p.x)
            return
        case .idle: return
        }
        touch = .dragging(p.x)
        lanes.move(to: p)
    }

    /// The finger lifted at `p`. Consume any remaining horizontal movement before ending.
    func touchEnded(at p: CGPoint) {
        touchMoved(to: p)
        if case .dragging = touch { lanes?.end(at: p, count: 1) }
        touch = .idle
    }

    /// The touch was taken away at `p`. A drag under way is kept where it is.
    func touchCancelled(at p: CGPoint) {
        if case .dragging = touch { lanes?.cancel(at: p) }
        touch = .idle
    }

    /// A trackpad or mouse-wheel scroll of `d` points pans along its larger axis, as on the Mac.
    func scrolled(by d: CGPoint) { pan(byPoints: abs(d.x) > abs(d.y) ? d.x : d.y) }

    /// Move the window so the content follows a movement of `dx` points.
    private func pan(byPoints dx: CGFloat) {
        guard let lanes else { return }
        lanes.model.pan(by: -Double(dx / max(1, lanes.geometry.width)) * lanes.model.viewDuration)
    }

    func capturePress(at p: CGPoint) -> Press? {
        guard let lanes, let plan = lanes.model.plan else { return nil }
        let o = lanes.model.outputFrame(ofDisplay: lanes.time(p.x))
        let clip = plan.moves.last { $0.track == lanes.lane(p.y) && o >= plan.destination($0) && o < plan.destination($0) + $0.lengthFrames }
        return Press(controller: lanes, hit: lanes.tapHit(at: p), chapterID: lanes.chapterHit(p)?.id, clipID: clip?.id)
    }

    func press(at p: CGPoint, count: Int) {
        if let hit = capturePress(at: p) { press(hit, count: count) }
    }

    func press(_ press: Press, count: Int) {
        guard let lanes, lanes === press.controller, let plan = lanes.model.plan else { return }
        let model = lanes.model
        var editID: UUID?
        if case .edit(let id) = press.hit.target { editID = id }
        switch LaneTouchPress.target(chapter: press.chapterID, clip: press.clipID, edit: editID, count: count) {
        case .chapter(let id):
            model.rangeSelection = nil
            model.selectChapter(id, audition: count >= 2)
        case .clip(let id):
            guard let clip = plan.moves.first(where: { $0.id == id }) else { return }
            model.selectedEditID = nil
            model.selectedMoveID = id
            if count >= 2 { model.auditionMove(clip) }
        case .replay(let id):
            model.rangeSelection = nil
            model.replay(id)
        case .lanes: lanes.tap(press.hit, count: count)
        }
    }
}
#endif
