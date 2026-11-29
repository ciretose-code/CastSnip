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
    /// Called with the picked URLs (never called when the user cancels).
    var done: ([URL]) -> Void
}

@MainActor
enum PlatformFilePicker {
    /// Shows the Files picker on iPad. (The Mac uses NSOpenPanel at the call site.)
    static func open(types: [UTType], allowsMultiple: Bool = false, done: @escaping ([URL]) -> Void) {
        FilePickerCenter.shared.present(FilePickerRequest(types: types, allowsMultiple: allowsMultiple, done: done))
    }
}

@MainActor
@Observable
final class FilePickerCenter {
    static let shared = FilePickerCenter()
    var current: FilePickerRequest?

    func present(_ r: FilePickerRequest) { current = r }

    /// The picker's result: access each file for this run, then hand the URLs over.
    func finish(_ result: Result<[URL], Error>) {
        guard let r = current else { return }
        current = nil
        guard case .success(let urls) = result, !urls.isEmpty else { return }
        for u in urls { SecurityScopedBookmarkStore.shared.rememberAndAccess(u) }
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
            isPresented: Binding(get: { center.current != nil }, set: { if !$0 { center.current = nil } }),
            allowedContentTypes: center.current?.types ?? [.item],
            allowsMultipleSelection: center.current?.allowsMultiple ?? false
        ) { result in
            center.finish(result)
        }
        #endif
    }
}

extension View {
    /// Hosts model-initiated file pickers (`PlatformFilePicker`) for this window.
    func filePickerHost() -> some View { modifier(FilePickerHost()) }
}
