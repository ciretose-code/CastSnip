//
//  PlatformFilePicker.swift
//  CastSnip
//
//  Choosing files from model and view code. The Mac keeps its NSOpenPanels at each call site
//  (titles, prompts and accessory views unchanged). On iPad, `PlatformFilePicker.open` asks
//  the window's `FilePickerHost` to show the Files picker (`fileImporter`), which also reaches
//  iCloud Drive and Google Drive. Picked files stay accessible for this run.
//

import SwiftUI
import UniformTypeIdentifiers

struct FilePickerRequest: Identifiable {
    let id = UUID()
    var types: [UTType]
    var allowsMultiple = false
    var defaultDirectory: URL? = nil
    /// Called with the picked URLs (never called when the user cancels).
    var done: ([URL]) -> Void

    static func notes(done: @escaping ([URL]) -> Void) -> Self {
        Self(types: [.item], defaultDirectory: .documentsDirectory, done: done)
    }
}

@MainActor
enum PlatformFilePicker {
    /// Shows the Files picker on iPad. (The Mac uses NSOpenPanel at the call site.)
    static func open(types: [UTType], allowsMultiple: Bool = false, done: @escaping ([URL]) -> Void) {
        FilePickerCenter.shared.present(FilePickerRequest(types: types, allowsMultiple: allowsMultiple, done: done))
    }

    static func openNotes(done: @escaping ([URL]) -> Void) {
        FilePickerCenter.shared.present(.notes(done: done))
    }
}

@MainActor
@Observable
final class FilePickerCenter {
    static let shared = FilePickerCenter()
    /// The request whose picker is showing.
    private(set) var current: FilePickerRequest?
    /// The request whose picker has gone away but whose result hasn't arrived yet. SwiftUI
    /// dismisses the picker (sets `isPresented` to false) before it calls `onCompletion`, so the
    /// request has to outlive the dismissal or the picked files have nowhere to go.
    @ObservationIgnored private var awaitingResult: FilePickerRequest?
    @ObservationIgnored private let bookmarks: SecurityScopedBookmarkStore

    init(bookmarks: SecurityScopedBookmarkStore = .shared) {
        self.bookmarks = bookmarks
    }

    var isPresenting: Bool { current != nil }

    func present(_ r: FilePickerRequest) {
        awaitingResult = nil   // a picker that was cancelled never reports; its request ends here
        current = r
    }

    /// The picker went away: either a result follows (`finish`), or the user cancelled and nothing does.
    func dismissed() {
        guard let r = current else { return }
        awaitingResult = r
        current = nil
    }

    /// The picker's result: access each file for this run, then hand the URLs over.
    func finish(_ result: Result<[URL], Error>) {
        guard let r = current ?? awaitingResult else { return }
        current = nil
        awaitingResult = nil
        guard case .success(let urls) = result, !urls.isEmpty else { return }
        for u in urls { bookmarks.rememberAndAccess(u) }
        r.done(urls)
    }
}

/// Hosts `PlatformFilePicker` requests for this window (iPad).
struct FilePickerHost: ViewModifier {
    @State private var center = FilePickerCenter.shared

    func body(content: Content) -> some View {
        #if os(macOS)
        content
        #else
        content.fileImporter(
            isPresented: Binding(get: { center.isPresenting }, set: { if !$0 { center.dismissed() } }),
            allowedContentTypes: center.current?.types ?? [.item],
            allowsMultipleSelection: center.current?.allowsMultiple ?? false
        ) { result in
            center.finish(result)
        }
        .fileDialogDefaultDirectory(center.current?.defaultDirectory)
        #endif
    }
}

extension View {
    /// Hosts model-initiated file pickers (`PlatformFilePicker`) for this window.
    func filePickerHost() -> some View { modifier(FilePickerHost()) }
}
