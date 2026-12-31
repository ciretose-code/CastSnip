//
//  PencilDoubleTap.swift
//  CastSnip (iPad)
//
//  Apple Pencil double-tap in the multitrack editor gives the selected edit a Yes verdict, and the
//  Edits-list row's swipe pan recognizer gives a Yes or No verdict to its row.
//

#if os(iOS)
import SwiftUI
import UIKit

struct PencilDoubleTapLayer: UIViewRepresentable {
    let model: MultitrackEditorModel

    func makeUIView(context: Context) -> PencilDoubleTapView { PencilDoubleTapView() }
    func updateUIView(_ view: PencilDoubleTapView, context: Context) { view.model = model }
}

/// Holds the Pencil interaction behind the editor and lets touches pass through.
final class PencilDoubleTapView: UIView, UIPencilInteractionDelegate {
    weak var model: MultitrackEditorModel?

    override init(frame: CGRect) {
        super.init(frame: frame)
        addInteraction(UIPencilInteraction(delegate: self))
    }

    required init?(coder: NSCoder) { return nil }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        doubleTapped(preferred: UIPencilInteraction.preferredTapAction)
    }

    /// Gives a Yes verdict unless double-tap is turned off in Settings.
    func doubleTapped(preferred: UIPencilPreferredAction) {
        guard preferred != .ignore else { return }
        model?.pencilDoubleTapped()
    }
}

/// The row pan begins only for a drag more across than up or down that the editor can judge.
/// For other drags the recognizer fails before it begins, leaving the touch to the list's scroll view.
struct EditRowSwipePan: UIGestureRecognizerRepresentable {
    let canBegin: @MainActor () -> Bool
    /// The translation while the row follows the finger.
    let changed: @MainActor (CGSize) -> Void
    /// The final translation and the velocity at release. `released` is false when the pan was interrupted.
    let ended: @MainActor (CGSize, _ velocity: CGSize, _ released: Bool) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var canBegin: @MainActor () -> Bool = { false }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer, canBegin() else { return false }
            let translation = pan.translation(in: pan.view)
            let velocity = pan.velocity(in: pan.view)
            return EditRowSwipe.read(
                CGSize(width: translation.x, height: translation.y),
                velocity: CGSize(width: velocity.x, height: velocity.y)
            ) == .swipe
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        context.coordinator.canBegin = canBegin
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        context.coordinator.canBegin = canBegin
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) { report(pan) }

    /// Passes the pan's current state to the row.
    func report(_ pan: UIPanGestureRecognizer) {
        let offset = pan.translation(in: pan.view), speed = pan.velocity(in: pan.view)
        let translation = CGSize(width: offset.x, height: offset.y)
        let velocity = CGSize(width: speed.x, height: speed.y)
        switch pan.state {
        case .began, .changed: changed(translation)
        case .ended: ended(translation, velocity, true)
        case .cancelled, .failed: ended(translation, velocity, false)
        default: break
        }
    }
}
#endif
