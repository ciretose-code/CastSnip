//
//  PlaygroundSheet.swift
//  CastSnip (iPad)
//
//  Image Playground's sheet. The chapter, concepts, style and completion are fixed when Generate is
//  tapped, and the host reads nothing else, so redraws of the editor don't reach the sheet.
//

#if os(iOS)
import Foundation
import ImagePlayground
import Observation
import OSLog
import SwiftUI

/// One use of Image Playground, fixed when Generate is tapped.
struct PlaygroundSession {
    let concepts: [String]
    let style: ImagePlaygroundStyle
    let available: Bool
    let onImage: @MainActor (URL) -> Void
    let onCloseWithoutImage: @MainActor () -> Void
}

/// The window's sheet, or the stable container of a modal inspector.
enum PlaygroundHost: Equatable {
    case window
    case inspector(UUID)
}

extension EnvironmentValues {
    @Entry var playgroundInspectorHost: PlaygroundHost? = nil
}

@MainActor
@Observable
final class PlaygroundPresenter {
    struct Presentation {
        let id = UUID()
        let host: PlaygroundHost
        let session: PlaygroundSession
    }

    private(set) var isPresented = false
    /// Kept after the sheet closes: SwiftUI can dismiss it before delivering the image.
    private(set) var presentation: Presentation?
    @ObservationIgnored private var madeImage = false
    @ObservationIgnored private var openedAt: TimeInterval = 0
    @ObservationIgnored private let logger = Logger(subsystem: "com.castsnip", category: "ImagePlayground")

    func open(_ new: PlaygroundSession, at host: PlaygroundHost = .window) {
        guard !isPresented else { return }
        presentation = Presentation(host: host, session: new)
        madeImage = false
        openedAt = ProcessInfo.processInfo.systemUptime
        isPresented = true
        logger.notice("Opening: available \(new.available), style \(new.style.id, privacy: .public)")
    }

    func presentation(for host: PlaygroundHost) -> Presentation? {
        guard presentation?.host == host else { return nil }
        return presentation
    }

    /// A dismissal can only close the presentation this binding was created for.
    func binding(for shown: Presentation?) -> Binding<Bool> {
        Binding(get: {
            self.isPresented && shown != nil && self.presentation?.id == shown?.id
        }, set: { presented in
            if !presented, let shown { self.didClose(shown) }
        })
    }

    /// The image callback can arrive after a later presentation has opened.
    func finish(_ url: URL, for shown: Presentation) {
        if presentation?.id == shown.id { madeImage = true }
        shown.session.onImage(url)
    }

    func didClose(_ shown: Presentation) {
        guard isPresented, presentation?.id == shown.id else { return }
        isPresented = false
        let seconds = ProcessInfo.processInfo.systemUptime - openedAt
        logger.notice("Closed after \(seconds, format: .fixed(precision: 1)) s, image \(self.madeImage)")
        if !madeImage { shown.session.onCloseWithoutImage() }
    }

    /// Removing a modal inspector also removes its sheet host.
    func inspectorDidDisappear(_ host: PlaygroundHost) {
        if let shown = presentation(for: host) { didClose(shown) }
    }
}

private struct PlaygroundSheet: View {
    let presenter: PlaygroundPresenter
    let host: PlaygroundHost

    var body: some View {
        let shown = presenter.presentation(for: host)
        let session = shown?.session
        Color.clear
            .imagePlaygroundSheet(isPresented: presenter.binding(for: shown),
                                  concepts: (session?.concepts ?? []).map { ImagePlaygroundConcept.text($0) },
                                  onCompletion: { url in
                if let shown { presenter.finish(url, for: shown) }
            })
            .imagePlaygroundGenerationStyle(session?.style ?? .illustration,
                                            in: [.illustration, .animation, .sketch, .externalProvider])
    }
}

private struct PlaygroundWindowHost: ViewModifier {
    @State private var presenter = PlaygroundPresenter()

    func body(content: Content) -> some View {
        content
            .background { PlaygroundSheet(presenter: presenter, host: .window) }
            .environment(presenter)
    }
}

private struct PlaygroundInspectorHost: ViewModifier {
    @Environment(PlaygroundPresenter.self) private var presenter: PlaygroundPresenter?
    @State private var host = PlaygroundHost.inspector(UUID())

    func body(content: Content) -> some View {
        content
            .background {
                if let presenter { PlaygroundSheet(presenter: presenter, host: host) }
            }
            .environment(\.playgroundInspectorHost, host)
            .onDisappear { presenter?.inspectorDidDisappear(host) }
    }
}

extension View {
    /// Hosts Image Playground's sheet. It sits in the background so its style applies only to the sheet.
    func playgroundSheetHost() -> some View {
        modifier(PlaygroundWindowHost())
    }

    /// A modal inspector presents above the window, using the window's presenter and a stable host.
    func playgroundInspectorSheetHost() -> some View {
        modifier(PlaygroundInspectorHost())
    }
}
#endif
