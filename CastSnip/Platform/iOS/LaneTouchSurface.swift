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
    /// The source position and target read when the finger landed.
    struct Press {
        fileprivate enum Target {
            case chapter(UUID), clip(UUID), edit(UUID), silence(MultitrackEditorModel.SilenceSelection)
            case gap(UUID), tightenCut(Cut), tightenOverride(UUID), audible(MultitrackEditorModel.AudibleSelection), empty
        }
        fileprivate let lanes: LaneInteractionController
        fileprivate let sourceTime: Double
        fileprivate let target: Target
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

    /// Measures the spread of direct touches even while the pinch recognizer is still possible.
    private final class TwoFingerPan: UIPanGestureRecognizer {
        private var fingers = Set<UITouch>()
        private var referenceDistance: CGFloat?
        private var distance: CGFloat? {
            let points = fingers.map { $0.location(in: view) }
            guard points.count == 2 else { return nil }
            return hypot(points[1].x - points[0].x, points[1].y - points[0].y)
        }
        var measuredScale: CGFloat? { TwoFingerIntent.scale(from: referenceDistance, to: distance) }
        func consumeScale() { referenceDistance = distance }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            fingers.formUnion(touches)
            if referenceDistance == nil { referenceDistance = distance }
            super.touchesBegan(touches, with: event)
        }
        override func reset() {
            super.reset()
            fingers.removeAll()
            referenceDistance = nil
        }
    }

    /// Tracks the tip through lift so a stroke can be recognized on its last movement.
    private final class PencilStroke: UIGestureRecognizer {
        private var start: CGPoint?
        private(set) var point = CGPoint.zero

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesBegan(touches, with: event)
            guard start == nil, let touch = touches.first else { return }
            point = touch.location(in: view)
            start = point
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesMoved(touches, with: event)
            advance(touches, ending: false)
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesEnded(touches, with: event)
            advance(touches, ending: true)
        }
        private func advance(_ touches: Set<UITouch>, ending: Bool) {
            guard let start, let touch = touches.first, let surface = view as? LaneTouchSurface else { return }
            guard state == .possible || state == .began || state == .changed else { return }
            point = touch.location(in: surface)
            let next = surface.pencilStrokeState(travel: point.x - start.x, active: state != .possible, ending: ending)
            if next != .possible { state = next }
        }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            super.touchesCancelled(touches, with: event)
            state = state == .possible ? .failed : .cancelled
        }
        /// Runs after every touch sequence, whether or not the stroke began.
        override func reset() {
            super.reset()
            start = nil
            (view as? LaneTouchSurface)?.pencilLifted()
        }
    }

    /// A pending grab keeps the silence mute and audible section selected when the finger landed, because their grabs
    /// name only an edge.
    private enum Touch {
        case idle, pending(CGPoint, LaneInteractionController.Grab, MultitrackEditorModel.SilenceSelection?,
                           MultitrackEditorModel.AudibleSelection?)
        case dragging(Double), panning(CGFloat)
    }
    private var lanes: LaneInteractionController?
    private var touch = Touch.idle
    private let drag = UIPanGestureRecognizer()
    /// The target under the tip at touchdown determines the stroke's role.
    private enum PencilRole { case idle, range(CGFloat, previous: MultitrackEditorModel.RangeSelection?), drag }
    /// Points the tip must travel across from touchdown before a Pencil stroke on the lanes draws or deletes a range.
    /// Tip jitter on a tap stays below it.
    static let pencilRangeTravel: CGFloat = 6
    private var pencil = PencilRole.idle
    private var pencilCanDelete = false
    private let pencilStroke = PencilStroke()
    private let pinch = UIPinchGestureRecognizer(), twoFingerPan = TwoFingerPan()
    private var twoFinger = TwoFingerIntent.undecided
    private var twoFingerStart = CGPoint.zero   // centroid at the start of the pan
    private var twoFingerHasZoomed = false
    /// Whether the pinch and the two-finger pan have begun and not yet reported their end. Both can end in one
    /// event, before either callback runs, so their states cannot show which end is still to come.
    private var pinchOpen = false, panOpen = false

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
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.allowedScrollTypesMask = []
        twoFingerPan.delegate = self   // recognizes together with the pinch
        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap))
        twoFingerTap.numberOfTouchesRequired = 2
        for g: UIGestureRecognizer in [twoFingerPan, twoFingerTap] { g.allowedTouchTypes = drag.allowedTouchTypes }
        for g: UIGestureRecognizer in [pinch, twoFingerPan] { g.addTarget(self, action: #selector(handleTwoFinger(_:))) }
        pencilStroke.addTarget(self, action: #selector(handlePencil(_:)))
        pencilStroke.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        for g: UIGestureRecognizer in [doubleTap, tap, drag, scroll, pinch, twoFingerPan, twoFingerTap, pencilStroke] {
            addGestureRecognizer(g)
        }
    }
    required init?(coder: NSCoder) { return nil }

    /// Keep one controller per model, so a drag under way survives a redraw, and refresh its geometry.
    func configure(model: MultitrackEditorModel, geometry: LaneInteractionController.Geometry) {
        if let lanes, lanes.model === model { lanes.geometry = geometry; return }
        if case .range = pencil { lanes?.model.endTouchDrag = nil }
        lanes = LaneInteractionController(model: model, geometry: geometry, reach: .touch)
        touch = .idle
        pencil = .idle
    }

    /// Record where a finger or Pencil lands before its recognizer reports movement, while the lanes are idle.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        guard drag.state == .possible, case .idle = pencil, let first = touches.first else { return }
        if first.type == .pencil { pencilBegan(at: first.location(in: self)) } else { touchBegan(at: first.location(in: self)) }
    }

    @objc private func handleTap(_ g: TapRecognizer) { if let hit = g.hit { press(hit, count: g.numberOfTapsRequired) } }
    @objc private func handleDrag(_ g: UIPanGestureRecognizer) {
        guard case .idle = pencil else { return }   // the Pencil took over before this finger moved
        switch g.state {
        case .began, .changed: touchMoved(to: g.location(in: self))
        case .ended: touchEnded(at: g.location(in: self))
        case .cancelled, .failed: touchCancelled(at: g.location(in: self))
        default: break
        }
    }
    @objc private func handlePencil(_ g: PencilStroke) {
        switch g.state {
        case .began, .changed: pencilMoved(to: g.point)
        case .ended: pencilEnded(at: g.point)
        case .cancelled: pencilCancelled(at: g.point)
        default: break
        }
    }
    @objc private func handleScroll(_ g: UIPanGestureRecognizer) {
        scrolled(by: g.translation(in: self))
        g.setTranslation(.zero, in: self)
    }
    @objc private func handleTwoFingerTap() { twoFingerTapped() }
    /// The pinch and the two-finger pan both report here. The first clear movement decides which acts.
    @objc private func handleTwoFinger(_ g: UIGestureRecognizer) {
        func active(_ r: UIGestureRecognizer) -> Bool { r.state == .began || r.state == .changed }
        let other: UIGestureRecognizer = g === pinch ? twoFingerPan : pinch
        let d: CGPoint = g === twoFingerPan || active(twoFingerPan) ? twoFingerPan.translation(in: self) : .zero
        let pinchActive = active(pinch)
        let scale = twoFingerPan.measuredScale ?? (pinchActive ? pinch.scale : 1)
        guard active(g) else {
            if g === twoFingerPan { twoFingerEnded(by: d, scale: scale, cancelled: g.state != .ended) }
            else { pinchEnded() }
            return
        }
        if g.state == .began {
            if !active(other) { resetTwoFinger() }
            twoFingerBegan(pinch: g === pinch)
        }
        let centroid = twoFingerPan.location(in: self)
        let anchor = pinchActive ? pinch.location(in: self).x : centroid.x
        if twoFingerMoved(from: CGPoint(x: centroid.x - d.x, y: centroid.y - d.y), by: d,
                          scale: scale, around: anchor) {
            twoFingerPan.consumeScale()
            if pinchActive { pinch.scale = 1 }
        }
    }

    /// What a finger landing at `p` would drag: what is selected, or a chapter by its flag. Anything else pans.
    func dragTarget(at p: CGPoint) -> LaneInteractionController.Grab? {
        guard let lanes, let grab = lanes.grab(at: p) else { return nil }
        switch grab {
        case .handle, .silence, .audible, .audibleMove, .selection: return grab
        case .chapter: return p.y < lanes.geometry.rulerHeight ? grab : nil
        case .clip(let id, _): return id == lanes.model.selectedMoveID ? grab : nil
        }
    }
    func touchBegan(at p: CGPoint) {
        touch = dragTarget(at: p).map { Touch.pending(p, $0, lanes?.model.selectedSilence, lanes?.model.selectedAudible) } ?? .panning(p.x)
    }
    /// The finger moved to `p`. A drag begins only past the slop, and only on what the finger landed on.
    func touchMoved(to p: CGPoint) {
        guard let lanes else { return }
        let t = lanes.time(p.x)
        switch touch {
        case .pending(let start, let landed, let silence, let audible):
            guard abs(p.x - start.x) > lanes.reach.slop else { return }
            guard sameTarget(landed, dragTarget(at: start)) else { touch = .idle; return }
            // A silence or audible edge belongs to the mute or section that was selected when the finger landed.
            if case .silence = landed, lanes.model.selectedSilence != silence { touch = .idle; return }
            if case .audible = landed, lanes.model.selectedAudible != audible { touch = .idle; return }
            lanes.begin(at: start, bothTracks: false)
            // Commit the drag where it is before a pass or export starts. Finger drags ignore the cancel point.
            lanes.model.endTouchDrag = { [weak self] in self?.touchCancelled(at: .zero) }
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
        lanes?.model.endTouchDrag = nil
    }
    func touchCancelled(at p: CGPoint) {
        if case .dragging = touch { lanes?.cancel(at: p) }
        touch = .idle
        lanes?.model.endTouchDrag = nil
    }

    /// A Pencil landing either picks up a draggable target or anchors a range on that lane.
    func pencilBegan(at p: CGPoint) {
        guard let lanes else { return }
        if let grab = pencilReach({ dragTarget(at: p) }) {
            pencil = .drag
            touch = .pending(p, grab, lanes.model.selectedSilence, lanes.model.selectedAudible)
        } else {
            pencil = .range(p.x, previous: lanes.model.rangeSelection)
            pencilCanDelete = !lanes.model.isBusy && lanes.model.plan != nil
            if pencilCanDelete {
                // A pass or export can start and finish between Pencil events.
                lanes.model.endTouchDrag = { [weak self] in self?.pencilCanDelete = false }
            }
            lanes.beginSelection(at: p, bothTracks: false)
        }
    }
    /// A range is recognized once the tip has travelled `pencilRangeTravel` across, a drag once it passes the Pencil
    /// slop. Less movement leaves the touch to the tap recognizers.
    func pencilStrokeState(travel: CGFloat, active: Bool, ending: Bool) -> UIGestureRecognizer.State {
        if active { return ending ? .ended : .changed }
        let recognized: Bool
        switch pencil {
        case .drag: recognized = abs(travel) > LaneInteractionController.Reach.pencil.slop
        case .range: recognized = abs(travel) >= Self.pencilRangeTravel
        case .idle: return .failed
        }
        if recognized { return ending ? .ended : .began }
        return ending ? .failed : .possible
    }
    func pencilMoved(to p: CGPoint) {
        switch pencil {
        case .drag: pencilReach { touchMoved(to: p) }
        case .range:
            if lanes?.model.isBusy == true { pencilCanDelete = false }
            lanes?.extendSelection(to: p)
        case .idle: break
        }
    }
    /// A stroke ending `pencilRangeTravel` or more left of where it landed cuts both tracks. One ending nearer its
    /// landing point, or a refused delete, restores the selection from before the stroke.
    func pencilEnded(at p: CGPoint) {
        switch pencil {
        case .drag: pencilReach { touchEnded(at: p) }
        case .range(let x, let previous):
            guard let lanes else { break }
            lanes.model.endTouchDrag = nil
            lanes.endSelection(at: p)
            // A stroke that ends near where it landed commits nothing.
            guard abs(p.x - x) >= Self.pencilRangeTravel else { lanes.model.rangeSelection = previous; break }
            if p.x < x {
                if pencilCanDelete, let swiped = lanes.model.rangeSelection,
                   lanes.deleteRange(from: swiped.start, to: swiped.end) { break }
                lanes.model.rangeSelection = previous
            }
        case .idle: break
        }
        pencil = .idle
    }
    /// Cancels an active Pencil drag as a finger drag, or leaves a range as drawn.
    func pencilCancelled(at p: CGPoint) {
        switch pencil {
        case .drag: pencilReach { touchCancelled(at: p) }
        case .range:
            lanes?.model.endTouchDrag = nil
            lanes?.cancel(at: p)
        case .idle: return
        }
        pencil = .idle
    }
    /// Releases a pending stroke when the recognizer resets.
    func pencilLifted() { pencilCancelled(at: .zero) }

    private func pencilReach<T>(_ body: () -> T) -> T {
        lanes?.reach = .pencil
        defer { lanes?.reach = .touch }
        return body()
    }

    /// A trackpad or mouse-wheel scroll of `d` points pans along its larger axis, as on the Mac.
    func scrolled(by d: CGPoint) { pan(byPoints: abs(d.x) > abs(d.y) ? d.x : d.y) }
    private func pan(byPoints dx: CGFloat) {
        guard let lanes, dx != 0 else { return }
        lanes.model.pan(by: -Double(dx / max(1, lanes.geometry.width)) * lanes.model.viewDuration)
    }

    /// A two-finger tap plays or pauses when the Play button is enabled.
    func twoFingerTapped() {
        guard let model = lanes?.model, model.plan != nil, model.autoEditRun == nil, model.chapterFindRun == nil else { return }
        model.togglePlay()
    }

    /// The pinch (`pinch`) or the two-finger pan began. The gesture's shared state is reset only once each one that
    /// began has reported its end.
    func twoFingerBegan(pinch: Bool) {
        if pinch { pinchOpen = true } else { panOpen = true }
    }

    /// Two fingers have moved their centroid by `d` from `start`, and their spread has changed by `scale` since it
    /// was last applied. The first clear movement starts a selection at `start` or zooms around `x`.
    /// Returns whether `scale` was applied, so subsequent changes use a fresh reference.
    @discardableResult
    func twoFingerMoved(from start: CGPoint, by d: CGPoint, scale: CGFloat, around x: CGFloat) -> Bool {
        guard let lanes else { return false }
        if twoFinger == .undecided { twoFingerStart = start }
        resolveTwoFinger(by: d, scale: scale)
        if twoFinger == .select { lanes.extendSelection(to: CGPoint(x: twoFingerStart.x + d.x, y: twoFingerStart.y + d.y)) }
        guard twoFinger == .zoom, scale != 1,
              twoFingerHasZoomed || TwoFingerIntent.spreadChanged(scale) else { return false }
        lanes.model.zoom(by: Double(scale), around: lanes.time(x))
        twoFingerHasZoomed = true
        return true
    }
    /// The two-finger pan ended: finishes the selection at the translated centroid. Cancellation keeps the last drawn
    /// range. Once the pinch has reported its end too, or never began, the next gesture can decide afresh.
    func twoFingerEnded(by d: CGPoint, scale: CGFloat = 1, cancelled: Bool) {
        if !cancelled { resolveTwoFinger(by: d, scale: scale) }
        if twoFinger == .select {
            let p = CGPoint(x: twoFingerStart.x + d.x, y: twoFingerStart.y + d.y)
            if cancelled { lanes?.cancel(at: p) }
            else { lanes?.endSelection(at: p) }
        }
        panOpen = false
        if !pinchOpen { resetTwoFinger() }
    }

    /// The pinch ended or was cancelled. Once the two-finger pan has reported its end too, or never began, the next
    /// gesture can decide afresh between selecting and zooming.
    func pinchEnded() {
        pinchOpen = false
        if !panOpen { resetTwoFinger() }
    }

    private func resolveTwoFinger(by d: CGPoint, scale: CGFloat) {
        guard twoFinger == .undecided else { return }
        twoFinger = .resolve(translation: d, scale: scale)
        if twoFinger == .select { lanes?.beginSelection(at: twoFingerStart, bothTracks: false) }
    }
    private func resetTwoFinger() {
        twoFinger = .undecided
        twoFingerHasZoomed = false
        pinchOpen = false
        panOpen = false
    }

    func capturePress(at p: CGPoint) -> Press? {
        guard let lanes, let plan = lanes.model.plan else { return nil }
        let model = lanes.model, display = lanes.time(p.x)
        let source = model.sourceTime(display)
        let o = model.outputFrame(ofDisplay: display), f = model.frame(source), lane = lanes.lane(p.y)
        let target: Press.Target
        if let chapter = lanes.chapterHit(p) {
            target = .chapter(chapter.id)
        } else if let clip = plan.moves.last(where: { move in
            let start = plan.destination(move)
            return move.track == lane && o >= start && o < start + move.lengthFrames
        }) {
            target = .clip(clip.id)
        } else if let edit = plan.edits.last(where: {
            model.showsEdit($0) && f >= $0.startFrame && f < $0.endFrame && lanes.edit($0, coversLaneAt: p.y)
        }) {
            target = .edit(edit.id)
        } else if let mute = plan.silenceMutes.last(where: { $0.track == lane && f >= $0.startFrame && f < $0.endFrame }) {
            target = .silence(.init(track: mute.track, startFrame: mute.startFrame, endFrame: mute.endFrame))
        } else if model.collapsed, lane != nil, let segment = plan.gapSegment(atOutput: o),
                  let (_, gap) = zip(plan.segments.filter(\.isGap), plan.gaps.sorted { $0.atFrame < $1.atFrame })
                    .first(where: { $0.0 == segment }) {
            target = .gap(gap.id)
        } else if model.showTightened, let cut = plan.tightenCuts.last(where: { f >= $0.startFrame && f < $0.endFrame }) {
            target = .tightenCut(cut)
        } else if model.showTightened, let kept = plan.tightenOverrides.last(where: { f >= $0.startFrame && f < $0.endFrame }) {
            target = .tightenOverride(kept.id)
        } else if let lane, let section = plan.audibleSection(track: lane, at: f) {
            target = .audible(.init(track: lane, startFrame: section.lowerBound, endFrame: section.upperBound))
        } else {
            target = .empty
        }
        return Press(lanes: lanes, sourceTime: source, target: target)
    }
    /// Dispatch the captured target and source position even if the timeline or filters have changed.
    func press(_ press: Press, count: Int) {
        guard let lanes, lanes === press.lanes, let plan = lanes.model.plan else { return }
        let model = lanes.model
        switch press.target {
        case .chapter(let id):
            guard model.chapters.contains(where: { $0.id == id }) else { return }   // deleted since the press
            model.rangeSelection = nil
            model.selectChapter(id, audition: count >= 2)
        case .clip(let id):
            guard let clip = plan.moves.first(where: { $0.id == id }) else { return }
            model.selectedEditID = nil
            model.selectedMoveID = id
            if count >= 2 { model.auditionMove(clip) }
        case .edit(let id):
            guard count >= 2 || plan.edits.contains(where: { $0.id == id && model.showsEdit($0) }) else { return }
            model.rangeSelection = nil
            if count >= 2 {
                model.replay(id)
            } else {
                model.select(id, audition: false, keepsView: true)
                model.seek(to: press.sourceTime)
            }
        case .silence(let sel):
            guard plan.silenceMutes.contains(where: {
                $0.track == sel.track && $0.startFrame == sel.startFrame && $0.endFrame == sel.endFrame
            }) else { return }   // trimmed or removed since the finger landed
            model.rangeSelection = nil
            model.selectedSilence = sel
            model.seek(to: press.sourceTime)
        case .gap(let id):
            guard model.collapsed, plan.gaps.contains(where: { $0.id == id }) else { return }
            model.rangeSelection = nil
            model.selectedEditID = nil
            model.selectedGapID = id
        case .tightenCut(let cut):
            guard model.showTightened, plan.tightenCuts.contains(cut) else { return }
            model.rangeSelection = nil
            model.selectedTightenCut = cut
            model.seek(to: press.sourceTime)
        case .tightenOverride(let id):
            guard model.showTightened, plan.tightenOverrides.contains(where: { $0.id == id }) else { return }
            model.rangeSelection = nil
            model.selectedTightenOverrideID = id
            model.seek(to: press.sourceTime)
        case .audible(let sel):
            guard plan.audibleSection(track: sel.track, at: sel.startFrame) == sel.startFrame..<sel.endFrame else {
                return   // reshaped or muted since the finger landed
            }
            model.rangeSelection = nil
            model.selectedAudible = sel
            model.seek(to: press.sourceTime)
            if count >= 2 { model.play(from: press.sourceTime) }
        case .empty:
            model.rangeSelection = nil
            model.selectedEditID = nil
            model.selectedMoveID = nil
            model.selectedGapID = nil
            model.selectedSilence = nil
            model.selectedAudible = nil
            model.selectedTightenCut = nil
            model.selectedTightenOverrideID = nil
            model.seek(to: press.sourceTime)
            if count >= 2 { model.play(from: press.sourceTime) }
        }
    }
}

extension LaneTouchSurface: UIGestureRecognizerDelegate {
    /// The two-finger pan runs alongside the pinch. `TwoFingerIntent` picks which acts.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === pinch
    }
}

/// What two fingers on the lanes are doing, from how far their centroid has moved and how much their spread has changed.
enum TwoFingerIntent: Equatable {
    case undecided, select, zoom
    static let travel: CGFloat = 16, spread: CGFloat = 0.08

    static func scale(from reference: CGFloat?, to distance: CGFloat?) -> CGFloat? {
        guard let reference, reference > 0, let distance, distance > 0 else { return nil }
        return distance / reference
    }

    /// Comparing the scale directly to the bounds includes the exact thresholds at 0.92 and 1.08.
    static func spreadChanged(_ scale: CGFloat) -> Bool { scale <= 1 - spread || scale >= 1 + spread }

    /// Undecided until the centroid has moved `travel` points or the spread has changed by `spread`. Then a
    /// selection when the movement is rightward, more across than up or down, and the spread stays within the threshold.
    /// Other movement zooms.
    static func resolve(translation d: CGPoint, scale: CGFloat) -> TwoFingerIntent {
        let pinched = spreadChanged(scale)
        guard pinched || hypot(d.x, d.y) >= travel else { return .undecided }
        return !pinched && d.x > abs(d.y) ? .select : .zoom
    }
}
#endif
