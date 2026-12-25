//
//  FilePickerCenterTests.swift
//  CastSnipTests
//
//  The hand-off between the Files picker and the code that asked for a file. SwiftUI closes
//  the picker before it reports what was picked, so the request has to survive the closing.
//  These tests drive the center in that order; they do not show a picker.
//

import Foundation
import Testing
import UniformTypeIdentifiers
@testable import CastSnip

@MainActor
struct FilePickerCenterTests {
    private func center() -> FilePickerCenter {
        let suite = "FilePickerCenterTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return FilePickerCenter(bookmarks: SecurityScopedBookmarkStore(defaults: defaults))
    }

    private let picked = [URL(fileURLWithPath: "/tmp/FilePickerCenterTests/one.mp3"),
                          URL(fileURLWithPath: "/tmp/FilePickerCenterTests/two.mp3")]

    @Test func resultThatArrivesAfterThePickerClosedIsDelivered() {
        let center = center()
        var got: [[URL]] = []
        center.present(FilePickerRequest(types: [.mp3], allowsMultiple: true) { got.append($0) })
        #expect(center.isPresenting)
        center.dismissed()                 // SwiftUI sets isPresented to false first
        #expect(!center.isPresenting)
        center.finish(.success(picked))    // then calls onCompletion
        #expect(got == [picked])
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
        var calls = 0
        center.present(FilePickerRequest(types: [.mp3]) { _ in calls += 1 })
        center.dismissed()
        center.finish(.failure(CocoaError(.fileReadNoPermission)))
        center.present(FilePickerRequest(types: [.mp3]) { _ in calls += 1 })
        center.dismissed()
        center.finish(.success([]))
        center.finish(.success(picked))
        #expect(calls == 0)
        #expect(!center.isPresenting)
    }

    @Test func dismissalWithNothingShownChangesNothing() {
        let center = center()
        center.dismissed()
        center.finish(.success(picked))
        #expect(!center.isPresenting)
    }
}
