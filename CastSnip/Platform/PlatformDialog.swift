//
//  PlatformDialog.swift
//  CastSnip
//
//  Confirmations and notices from model code. On the Mac they stay the app-modal NSAlert
//  they have always been (the answer arrives before the call returns). On iPad they are
//  SwiftUI alerts shown by `DialogHost` at the root of the window, and the answer arrives
//  when the user taps a button.
//

import SwiftUI
#if os(macOS)
import AppKit
#endif

/// One alert: a title, a message, and buttons. The first button is the default action.
struct DialogRequest: Identifiable {
    struct Choice {
        var title: String
        var role: ButtonRole?
    }

    let id = UUID()
    var title: String
    var message: String
    var style: Style = .informational
    var choices: [Choice]
    /// Called with the index of the chosen button (the last one, Cancel, when dismissed and `onDismiss` is nil).
    var answer: (Int) -> Void
    /// Called instead of `answer` when the alert closes without a button being chosen.
    var onDismiss: (() -> Void)? = nil

    enum Style { case informational, warning }
}

@MainActor
enum PlatformDialog {
    /// Asks a yes/no question; `done(true)` when the user picks `confirm`.
    static func confirm(_ title: String, message: String, confirm: String, cancel: String = "Cancel",
                        style: DialogRequest.Style = .informational, destructive: Bool = false,
                        done: @escaping (Bool) -> Void) {
        ask(title, message: message, style: style,
            choices: [.init(title: confirm, role: destructive ? .destructive : nil), .init(title: cancel, role: .cancel)]) {
            done($0 == 0)
        }
    }

    /// A notice with an OK button.
    static func inform(_ title: String, message: String, style: DialogRequest.Style = .informational,
                       done: @escaping () -> Void = {}) {
        ask(title, message: message, style: style, choices: [.init(title: "OK", role: nil)]) { _ in done() }
    }

    /// Any number of buttons; `done` gets the chosen index.
    static func ask(_ title: String, message: String, style: DialogRequest.Style = .informational,
                    choices: [DialogRequest.Choice], done: @escaping (Int) -> Void) {
        #if os(macOS)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        if style == .warning { alert.alertStyle = .warning }
        let plainOK = choices.count == 1 && choices[0].title == "OK"
        if !plainOK { for c in choices { alert.addButton(withTitle: c.title) } }
        let response = alert.runModal()
        done(plainOK ? 0 : max(0, response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue))
        #else
        DialogCenter.shared.present(DialogRequest(title: title, message: message, style: style, choices: choices, answer: done))
        #endif
    }
}

/// The alerts waiting to be shown on iPad (one at a time, in order).
@MainActor
@Observable
final class DialogCenter {
    static let shared = DialogCenter()
    private(set) var current: DialogRequest?
    private var queue: [DialogRequest] = []

    func present(_ r: DialogRequest) {
        if current == nil { current = r } else { queue.append(r) }
    }

    func answer(_ index: Int, for id: UUID) {
        guard let r = current, r.id == id else { return }
        current = queue.isEmpty ? nil : queue.removeFirst()
        r.answer(index)
    }

    func dismiss(_ id: UUID) {
        guard let r = current, r.id == id else { return }
        guard let onDismiss = r.onDismiss else {
            answer(r.choices.count - 1, for: id)
            return
        }
        current = queue.isEmpty ? nil : queue.removeFirst()
        onDismiss()
    }
}

/// Shows `DialogCenter`'s alerts (iPad). On the Mac the alerts are modal NSAlerts instead.
struct DialogHost: ViewModifier {
    @State private var center = DialogCenter.shared

    func body(content: Content) -> some View {
        #if os(macOS)
        content
        #else
        let request = center.current
        content.alert(request?.title ?? "", isPresented: Binding(
            get: { request != nil && center.current?.id == request?.id },
            set: { shown in
                if !shown, let id = request?.id {
                    Task { @MainActor in center.dismiss(id) }
                }
            }
        ), presenting: request) { r in
            ForEach(Array(r.choices.enumerated()), id: \.offset) { i, c in
                Button(c.title, role: c.role) { center.answer(i, for: r.id) }
            }
        } message: { r in
            Text(r.message)
        }
        #endif
    }
}

extension View {
    /// Hosts model-initiated alerts (`PlatformDialog`) for this window.
    func dialogHost() -> some View { modifier(DialogHost()) }
}
