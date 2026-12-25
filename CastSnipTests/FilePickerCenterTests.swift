//
//  FilePickerCenterTests.swift
//  CastSnipTests
//
//  The hand-off between the Files picker and the code that asked for a file. SwiftUI closes
//  the picker before it reports what was picked, so the request has to survive the closing.
//  The center tests drive that order; iPad window tests also show the picker over a sheet.
//

import Foundation
import Testing
import UniformTypeIdentifiers
#if os(iOS)
import Observation
import SwiftUI
import UIKit
#endif
@testable import CastSnip

@MainActor
private func isolatedPickerCenter() -> FilePickerCenter {
    let suite = "FilePickerCenterTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return FilePickerCenter(bookmarks: SecurityScopedBookmarkStore(defaults: defaults))
}

@MainActor
struct FilePickerCenterTests {
    private func center() -> FilePickerCenter {
        isolatedPickerCenter()
    }

    private let picked = [URL(fileURLWithPath: "/tmp/FilePickerCenterTests/one.mp3"),
                          URL(fileURLWithPath: "/tmp/FilePickerCenterTests/two.mp3")]

    @Test func resultThatArrivesAfterThePickerClosedIsDelivered() throws {
        let center = center(), window = UUID()
        center.addHost(window)
        var got: [[URL]] = []
        center.present(FilePickerRequest(types: [.mp3], allowsMultiple: true) { got.append($0) })
        #expect(center.isPresenting)
        let request = try #require(center.request(for: window))
        center.dismissed(request.id)       // SwiftUI sets isPresented to false first
        #expect(!center.isPresenting)
        #expect(center.resultID(for: window) == request.id)
        center.finish(.success(picked), for: request.id)    // then calls onCompletion
        #expect(got == [picked])
        #expect(center.resultID(for: window) == nil)
        center.finish(.success(picked))    // a second report has no request left to answer
        #expect(got == [picked])
    }

    @Test func resultThatArrivesWhileThePickerIsStillShownIsDelivered() {
        let center = center()
        var got: [[URL]] = []
        center.present(FilePickerRequest(types: [.mp3]) { got.append($0) })
        center.finish(.success([picked[0]]))
        #expect(got == [[picked[0]]])
        #expect(!center.isPresenting)
    }

    @Test func cancelledPickerNeverAnswersAndDoesNotLeakIntoTheNextOne() {
        let center = center()
        var first: [[URL]] = [], second: [[URL]] = []
        center.present(FilePickerRequest(types: [.mp3]) { first.append($0) })
        center.dismissed()                 // cancel: no onCompletion follows
        center.present(FilePickerRequest(types: [.image]) { second.append($0) })
        #expect(center.current?.types == [.image])
        center.dismissed()
        center.finish(.success([picked[1]]))
        #expect(first.isEmpty)
        #expect(second == [[picked[1]]])
    }

    @Test func notesPickerStartsInDocumentsWithoutChangingLaterPickers() throws {
        let center = center()
        center.present(.notes { _ in })
        let notes = try #require(center.current)
        #expect(notes.types == [.item])
        #expect(notes.defaultDirectory == URL.documentsDirectory)
        center.dismissed()
        center.present(FilePickerRequest(types: [.mp3], allowsMultiple: true) { _ in })
        let audio = try #require(center.current)
        #expect(audio.types == [.mp3])
        #expect(audio.allowsMultiple)
        #expect(audio.defaultDirectory == nil)
        center.dismissed()
        center.present(FilePickerRequest(types: [.image]) { _ in })
        let image = try #require(center.current)
        #expect(image.types == [.image])
        #expect(image.defaultDirectory == nil)
    }

    @Test func failureOrNothingPickedCallsNobodyAndClearsTheRequest() {
        let center = center()
        var calls = 0, failures = 0
        center.present(FilePickerRequest(types: [.mp3], done: { _ in calls += 1 }, failed: { failures += 1 }))
        #expect(center.isPresenting)
        center.dismissed()
        center.finish(.failure(CocoaError(.fileReadNoPermission)))
        #expect(failures == 1 && calls == 0)
        #expect(!center.isPresenting)
        center.present(FilePickerRequest(types: [.mp3], done: { _ in calls += 1 }, failed: { failures += 1 }))
        center.dismissed()
        center.finish(.success([]))
        center.finish(.success(picked))
        #expect(calls == 0)
        #expect(failures == 1)
        #expect(!center.isPresenting)
    }

    @Test func dismissalWithNothingShownChangesNothing() {
        let center = center()
        center.dismissed()
        center.finish(.success(picked))
        #expect(!center.isPresenting)
    }

    @Test func aRequestThatWasNeverShownDoesNotBlockTheNextOne() throws {
        let center = center(), window = UUID()
        center.addHost(window)
        var first: [[URL]] = [], second: [[URL]] = []
        center.present(FilePickerRequest(types: [.mp3]) { first.append($0) })
        let stale = try #require(center.current)   // no picker opened, so nothing reports back
        center.present(FilePickerRequest(types: [.image]) { second.append($0) })
        #expect(center.request(for: window)?.types == [.image])
        center.dismissed(stale.id)                 // the replaced importer reports late
        center.finish(.success(picked), for: stale.id)
        #expect(center.isPresenting && first.isEmpty && second.isEmpty)
        center.dismissed()
        center.finish(.success(picked), for: stale.id)
        center.finish(.success([picked[1]]))
        #expect(first.isEmpty && second == [[picked[1]]])
    }

    @Test func aRequestAfterADismissedOneIsPresented() {
        let center = center()
        center.present(FilePickerRequest(types: [.mp3]) { _ in })
        #expect(center.isPresenting)
        center.dismissed()
        #expect(!center.isPresenting)
        center.present(FilePickerRequest(types: [.image]) { _ in })
        #expect(center.isPresenting)
    }

    @Test func onlyTheFrontHostPresentsAndAClosedSheetLeavesNoRequest() throws {
        let center = center(), window = UUID(), sheet = UUID()
        center.addHost(window)
        center.present(FilePickerRequest(types: [.mp3]) { _ in })
        try #require(center.request(for: window) != nil && center.isPresenting)
        center.addHost(sheet)
        #expect(!center.isPresenting)
        #expect(center.request(for: window) == nil && center.request(for: sheet) == nil)
        center.removeHost(sheet)
        #expect(!center.isPresenting && center.request(for: window) == nil)

        var got: [[URL]] = []
        center.addHost(sheet)
        center.addHost(window)                     // appearing again doesn't move it in front
        center.present(FilePickerRequest(types: [.image]) { got.append($0) })
        let request = try #require(center.request(for: sheet))
        #expect(center.request(for: window) == nil)
        center.removeHost(sheet)
        #expect(!center.isPresenting && center.request(for: window) == nil)
        #expect(center.resultID(for: sheet) == nil)
        center.finish(.success(picked), for: request.id)
        #expect(got.isEmpty)

        center.addHost(sheet)
        center.present(FilePickerRequest(types: [.image]) { got.append($0) })
        let closing = try #require(center.request(for: sheet))
        center.dismissed(closing.id)
        #expect(center.resultID(for: sheet) == closing.id)
        center.removeHost(sheet)
        center.finish(.success(picked), for: closing.id)
        #expect(got.isEmpty && center.resultID(for: sheet) == nil)

        center.present(FilePickerRequest(types: [.mp3]) { _ in })
        #expect(center.request(for: window) != nil)
    }

    @Test func aResultStillArrivesAfterASheetTakesOver() throws {
        let center = center(), window = UUID(), sheet = UUID()
        center.addHost(window)
        var got: [[URL]] = []
        center.present(FilePickerRequest(types: [.mp3], allowsMultiple: true) { got.append($0) })
        let request = try #require(center.request(for: window))
        center.addHost(sheet)
        try #require(center.hosts.top == sheet)
        center.finish(.success(picked), for: request.id)
        #expect(got == [picked])
        center.finish(.success(picked), for: request.id)
        #expect(got == [picked])
    }

    @Test(arguments: [true, false])
    func resizingAnInspectorKeepsItsPickerAndDeliversTheResult(dismissFirst: Bool) throws {
        let center = center(), window = UUID(), inspector = UUID()
        center.addHost(window)
        center.addHost(inspector)
        var got: [[URL]] = []
        center.present(FilePickerRequest(types: [.image]) { got.append($0) })
        let request = try #require(center.request(for: inspector))
        try #require(center.request(for: window) == nil)

        center.deactivateHost(inspector)
        #expect(center.request(for: inspector)?.id == request.id)
        #expect(center.request(for: window) == nil)
        if dismissFirst {
            center.dismissed(request.id)
            #expect(center.hosts.top == window && !center.isPresenting)
            #expect(center.resultID(for: inspector) == request.id)
        }
        center.finish(.success(picked), for: request.id)
        #expect(got == [picked])
        #expect(center.hosts.top == window && !center.isPresenting)

        center.present(FilePickerRequest(types: [.image]) { _ in })
        #expect(center.request(for: window) != nil && center.request(for: inspector) == nil)
    }

    @Test func resizingAnInspectorBetweenDismissalAndCompletionKeepsTheResult() throws {
        let center = center(), window = UUID(), inspector = UUID()
        center.addHost(window)
        center.addHost(inspector)
        var got: [[URL]] = []
        center.present(FilePickerRequest(types: [.image]) { got.append($0) })
        let request = try #require(center.request(for: inspector))
        center.dismissed(request.id)
        try #require(center.resultID(for: inspector) == request.id && !center.isPresenting)

        center.deactivateHost(inspector)
        #expect(center.hosts.top == window)
        #expect(center.resultID(for: inspector) == request.id)
        center.finish(.success(picked), for: request.id)
        #expect(got == [picked])
    }

    @Test func closingAResizedInspectorStillDiscardsItsRequest() throws {
        let center = center(), window = UUID(), inspector = UUID()
        center.addHost(window)
        center.addHost(inspector)
        var got: [[URL]] = []
        center.present(FilePickerRequest(types: [.image]) { got.append($0) })
        let request = try #require(center.request(for: inspector))
        center.deactivateHost(inspector)
        try #require(center.request(for: inspector)?.id == request.id)

        center.removeHost(inspector)
        #expect(center.hosts.top == window && !center.isPresenting)
        #expect(center.resultID(for: inspector) == nil)
        center.finish(.success(picked), for: request.id)
        #expect(got.isEmpty)
    }
}

@MainActor
struct DialogHostTests {
    @Test func anAlertShowsInFrontAndMovesToTheWindowWhenTheSheetCloses() throws {
        let center = DialogCenter(), window = UUID(), sheet = UUID()
        var answers: [Int] = []
        center.addHost(window)
        center.addHost(sheet)
        center.present(DialogRequest(title: "Question", message: "", choices: [.init(title: "OK", role: nil)]) { answers.append($0) })
        let alert = try #require(center.request(for: sheet))
        #expect(center.request(for: window) == nil)
        center.removeHost(sheet)
        center.dismiss(alert.id, from: sheet)
        #expect(center.request(for: window)?.title == "Question" && answers.isEmpty)
        center.answer(0, for: alert.id)
        #expect(answers == [0] && center.current == nil)
    }
}

#if os(iOS)
@MainActor
@Suite(.serialized)
struct FilePickerWindowTests {
    @Observable
    final class SheetState {
        var isOpen = true
        var hostIsActive = true
    }

    private struct PickerWindow: View {
        @Bindable var sheet: SheetState
        let center: FilePickerCenter
        let sheetHasHost: Bool

        var body: some View {
            Color.white
                .sheet(isPresented: $sheet.isOpen) {
                    if sheetHasHost {
                        Color.gray.filePickerHost(center, isActive: sheet.hostIsActive)
                    } else {
                        Color.gray
                    }
                }
                .filePickerHost(center)
        }
    }

    private struct EncodeWindow: View {
        @Bindable var sheet: SheetState
        let options: PadAppState.EncodeOptions

        var body: some View {
            Color.white
                .sheet(isPresented: $sheet.isOpen) {
                    EncodeOptionsSheet(options: options) { _ in }
                }
                .dialogHost()
        }
    }

    /// Puts the view in a key window on the test host's scene. `done` removes it.
    private func showInWindow<V: View>(_ view: V) throws -> (window: UIWindow, done: () -> Void) {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: CGSize(width: 1000, height: 800))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return (window, {
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        })
    }

    private func presentedControllers(in window: UIWindow) -> [UIViewController] {
        var controllers: [UIViewController] = []
        var next = window.rootViewController?.presentedViewController
        while let controller = next {
            controllers.append(controller)
            next = controller.presentedViewController
        }
        return controllers
    }

    private func containsPicker(_ controller: UIViewController) -> Bool {
        controller is UIDocumentPickerViewController || controller.children.contains { containsPicker($0) }
    }

    private func pickerIsOpen(in window: UIWindow) -> Bool {
        presentedControllers(in: window).contains { containsPicker($0) }
    }

    private func wait(until done: () -> Bool) async throws {
        for _ in 0..<100 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(done())
    }

    private func waitForSheet(in window: UIWindow) async throws {
        try await wait {
            let controllers = presentedControllers(in: window)
            return controllers.count == 1 && !controllers[0].isBeingPresented
                && controllers[0].transitionCoordinator == nil && !pickerIsOpen(in: window)
        }
    }

    @Test(.timeLimit(.minutes(1))) func pickerOpensOverASheet() async throws {
        let center = isolatedPickerCenter(), sheet = SheetState()
        let shown = try showInWindow(PickerWindow(sheet: sheet, center: center, sheetHasHost: true))
        defer { shown.done() }
        try await waitForSheet(in: shown.window)
        try #require(center.hosts.top != nil)
        let presentedSheet = try #require(presentedControllers(in: shown.window).first)
        center.present(FilePickerRequest(types: [.image]) { _ in })
        try await wait {
            let controllers = presentedControllers(in: shown.window)
            return controllers.first === presentedSheet && controllers.dropFirst().contains { containsPicker($0) }
        }
    }

    @Test(.timeLimit(.minutes(1))) func deactivatingAHostKeepsItsPresentedPicker() async throws {
        let center = isolatedPickerCenter(), sheet = SheetState()
        let shown = try showInWindow(PickerWindow(sheet: sheet, center: center, sheetHasHost: true))
        defer { shown.done() }
        try await waitForSheet(in: shown.window)
        let host = try #require(center.hosts.top)
        center.present(FilePickerRequest(types: [.image]) { _ in })
        let request = try #require(center.request(for: host))
        try await wait { pickerIsOpen(in: shown.window) }

        sheet.hostIsActive = false
        try await Task.sleep(for: .milliseconds(500))
        #expect(pickerIsOpen(in: shown.window))
        #expect(center.request(for: host)?.id == request.id)
        center.dismissed(request.id)
        #expect(center.hosts.top != host && center.resultID(for: host) == request.id)
    }

    @Test(.timeLimit(.minutes(1))) func pickerOpensAfterARequestThatCouldNotBeShown() async throws {
        let center = isolatedPickerCenter(), sheet = SheetState()
        let shown = try showInWindow(PickerWindow(sheet: sheet, center: center, sheetHasHost: false))
        defer { shown.done() }
        try await waitForSheet(in: shown.window)
        let windowHost = try #require(center.hosts.top)
        center.present(FilePickerRequest(types: [.image]) { _ in })
        try await Task.sleep(for: .milliseconds(500))
        try #require(!pickerIsOpen(in: shown.window))
        try #require(center.request(for: windowHost) != nil, "the importer never reported back")

        sheet.isOpen = false
        try await wait { presentedControllers(in: shown.window).isEmpty }
        try #require(center.isPresenting, "the blocked request is still set")
        center.present(FilePickerRequest(types: [.image]) { _ in })
        try await wait { pickerIsOpen(in: shown.window) }
    }

    @Test(.timeLimit(.minutes(1))) func aSheetTakingOverDropsABlockedRequest() async throws {
        let center = isolatedPickerCenter(), sheet = SheetState()
        sheet.hostIsActive = false
        let shown = try showInWindow(PickerWindow(sheet: sheet, center: center, sheetHasHost: true))
        defer { shown.done() }
        try await waitForSheet(in: shown.window)
        let windowHost = try #require(center.hosts.top)
        center.present(FilePickerRequest(types: [.image]) { _ in })
        try await Task.sleep(for: .milliseconds(500))
        try #require(center.request(for: windowHost) != nil && !pickerIsOpen(in: shown.window))

        sheet.hostIsActive = true
        try await wait { center.hosts.top != nil && center.hosts.top != windowHost }
        #expect(!center.isPresenting)

        sheet.isOpen = false
        try await wait { center.hosts.top == windowHost }
        try await Task.sleep(for: .milliseconds(500))
        #expect(!pickerIsOpen(in: shown.window))
        center.present(FilePickerRequest(types: [.image]) { _ in })
        try await wait { pickerIsOpen(in: shown.window) }
    }

    @Test(.timeLimit(.minutes(1))) func settingsHostsPickersAndAlertsWhileOpen() async throws {
        let pickers = FilePickerCenter.shared, dialogs = DialogCenter.shared
        let pickerHost = pickers.hosts.top, dialogHost = dialogs.hosts.top
        let shown = try showInWindow(PadSettingsView(silenceSettings: .shared))
        defer { if !shown.window.isHidden { shown.done() } }
        try await wait {
            pickers.hosts.top != nil && pickers.hosts.top != pickerHost
                && dialogs.hosts.top != nil && dialogs.hosts.top != dialogHost
        }
        shown.done()
        try await wait { pickers.hosts.top == pickerHost && dialogs.hosts.top == dialogHost }
    }

    @Test(.timeLimit(.minutes(1))) func encodeOptionsHoldAlertsWhileOpen() async throws {
        let pickers = FilePickerCenter.shared, dialogs = DialogCenter.shared
        try #require(dialogs.current == nil)
        let pickerHost = pickers.hosts.top, dialogHost = dialogs.hosts.top
        let options = PadAppState.EncodeOptions(source: URL(fileURLWithPath: "/tmp/episode.wav"),
                                                requiresTags: false, isSaveAs: false, format: .showDefault,
                                                includeTags: false, isShowFile: false)
        let sheet = SheetState()
        sheet.isOpen = false
        let shown = try showInWindow(EncodeWindow(sheet: sheet, options: options))
        defer { if !shown.window.isHidden { shown.done() } }
        try await wait { dialogs.hosts.top != nil && dialogs.hosts.top != dialogHost }
        let windowHost = try #require(dialogs.hosts.top)

        sheet.isOpen = true
        try await waitForSheet(in: shown.window)
        try await wait { dialogs.hosts.top != nil && dialogs.hosts.top != windowHost }
        #expect(pickers.hosts.top == pickerHost)
        let encodeSheet = try #require(presentedControllers(in: shown.window).first)

        var answers: [Int] = []
        let request = DialogRequest(title: "Question", message: "", choices: [.init(title: "OK", role: nil)]) {
            answers.append($0)
        }
        dialogs.present(request)
        defer { if dialogs.current?.id == request.id { dialogs.answer(0, for: request.id) } }
        try await Task.sleep(for: .milliseconds(500))
        #expect(presentedControllers(in: shown.window) == [encodeSheet])
        #expect(dialogs.current?.id == request.id && answers.isEmpty)

        sheet.isOpen = false
        try await wait {
            let controllers = presentedControllers(in: shown.window)
            return controllers.count == 1 && controllers[0] !== encodeSheet
        }
        #expect(dialogs.request(for: windowHost)?.id == request.id)
        dialogs.answer(0, for: request.id)
        #expect(answers == [0])
        shown.done()
        try await wait { dialogs.hosts.top == dialogHost && pickers.hosts.top == pickerHost }
    }
}
#endif
