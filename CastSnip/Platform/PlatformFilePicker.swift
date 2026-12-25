//
//  PlatformFilePicker.swift
//  CastSnip
//
//  Choosing files from model and view code. The Mac keeps its NSOpenPanels at each call site
//  (titles, prompts and accessory views unchanged). On iPad, `PlatformFilePicker.open` asks
//  the front `FilePickerHost` (the window's, or an open sheet's) to show the Files picker
//  (`fileImporter`), which also reaches iCloud Drive and Google Drive. Picked files stay accessible for this run.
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
    /// Called when the picker reports an error instead of files.
    var failed: () -> Void = {}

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
    private(set) var hosts = PresentationHosts()
    /// The host that was in front when `current` was requested. Only it shows the picker.
    private var currentHost: UUID?
    /// An inspector that became a column while its picker was open. It stays registered
    /// until the picker closes, so the presenting binding stays true during the transition.
    private var deactivatedHost: UUID?

    init(bookmarks: SecurityScopedBookmarkStore = .shared) {
        self.bookmarks = bookmarks
    }

    var isPresenting: Bool { current != nil }

    func present(_ r: FilePickerRequest) {
        awaitingResult = nil   // a picker that was cancelled never reports; its request ends here
        unregisterDeactivatedHost()
        current = r
        currentHost = hosts.top
    }

    func request(for host: UUID) -> FilePickerRequest? {
        currentHost == host && hosts.top == host ? current : nil
    }

    /// Keeps a completion tied to its request even after SwiftUI has dismissed the picker.
    func resultID(for host: UUID) -> UUID? {
        currentHost == host ? (current ?? awaitingResult)?.id : nil
    }

    func addHost(_ id: UUID) {
        if deactivatedHost == id { deactivatedHost = nil }
        let front = hosts.top
        hosts.add(id)
        // A request the new sheet covers must not open its picker when the sheet closes.
        // A result already on its way is still delivered.
        if hosts.top != front { dismissed() }
    }

    /// An inspector changing to regular width stops hosting new requests after its picker
    /// closes. A completion may still arrive after it stops being a sheet.
    func deactivateHost(_ id: UUID) {
        if currentHost == id && current != nil {
            deactivatedHost = id
        } else {
            hosts.remove(id)
        }
    }

    private func unregisterDeactivatedHost() {
        guard let host = deactivatedHost else { return }
        hosts.remove(host)
        deactivatedHost = nil
    }

    /// A closing sheet takes its request with it, so the picker can't open later over the window.
    func removeHost(_ id: UUID) {
        hosts.remove(id)
        if deactivatedHost == id { deactivatedHost = nil }
        if currentHost == id {
            current = nil
            awaitingResult = nil
            currentHost = nil
        }
    }

    /// The picker went away: either a result follows (`finish`), or the user cancelled and nothing does.
    /// `id` is the request whose picker closed; nil means the current one.
    func dismissed(_ id: UUID? = nil) {
        guard let r = current, id == nil || id == r.id else { return }
        awaitingResult = r
        current = nil
        unregisterDeactivatedHost()
    }

    /// The picker's result: access each file for this run, then hand the URLs over.
    func finish(_ result: Result<[URL], Error>, for id: UUID? = nil) {
        guard let r = current ?? awaitingResult, id == nil || id == r.id else { return }
        current = nil
        awaitingResult = nil
        currentHost = nil
        unregisterDeactivatedHost()
        switch result {
        case .failure:
            r.failed()
        case .success(let urls):
            guard !urls.isEmpty else { return }
            for u in urls { bookmarks.rememberAndAccess(u) }
            r.done(urls)
        }
    }
}

/// Shows `PlatformFilePicker` requests while this view is in front (iPad).
struct FilePickerHost: ViewModifier {
    let center: FilePickerCenter
    let isActive: Bool
    @State private var host = UUID()
    /// The request the importer was told to show. It follows `request` a moment later, so the
    /// importer sees false before every new request. Otherwise a request that something else on
    /// screen blocked would hold it at true, and no later picker would open.
    @State private var shownID: UUID?

    func body(content: Content) -> some View {
        #if os(macOS)
        content
        #else
        let request = center.request(for: host)
        let resultID = center.resultID(for: host)
        content
            .background {
                Color.clear
                    .fileImporter(
                        isPresented: Binding(get: { request != nil && shownID == request?.id && center.request(for: host)?.id == request?.id },
                                             set: { if !$0, let request { center.dismissed(request.id) } }),
                        allowedContentTypes: request?.types ?? [.item],
                        allowsMultipleSelection: request?.allowsMultiple ?? false
                    ) { result in
                        if let resultID { center.finish(result, for: resultID) }
                    }
                    .fileDialogDefaultDirectory(request?.defaultDirectory)
            }
            .task(id: request?.id) {
                try? await Task.sleep(for: .milliseconds(50))   // the same update, or one right after it, is too soon
                if !Task.isCancelled { shownID = request?.id }
            }
            .modifier(HostRegistration(isActive: isActive, add: { center.addHost(host) },
                                       remove: { center.removeHost(host) }, deactivate: { center.deactivateHost(host) }))
        #endif
    }
}

extension View {
    /// Hosts file pickers (`PlatformFilePicker`) for this window or sheet.
    func filePickerHost(_ center: FilePickerCenter = .shared, isActive: Bool = true) -> some View {
        modifier(FilePickerHost(center: center, isActive: isActive))
    }

    /// Hosts pickers and alerts in a sheet, which covers the window's own hosts while it is open.
    func sheetHosts(isActive: Bool = true) -> some View {
        dialogHost(isActive: isActive).filePickerHost(isActive: isActive)
    }
}
