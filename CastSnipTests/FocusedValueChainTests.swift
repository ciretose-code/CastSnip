//
//  FocusedValueChainTests.swift
//  CastSnipTests
//
//  Guard for a stack overflow on hover (2026-11-27). A focused value
//  stored in `CastSnipApp` let each render capture the previous render's closures: the
//  app-scoped environment closures (`openPodcast`, `documentActions`) capture the app
//  value, the app value held the focused `EditorCommands`, and those closures capture
//  `ContentView`, which holds the environment closures. The chain grew by one generation
//  per render until releasing it (~33,000 levels) overflowed the main thread's stack.
//  Focused values belong in a separate `Commands` type (`EditorMenuCommands`).
//

import Foundation
import Testing

struct FocusedValueChainTests {
    @Test func appStructStoresNoFocusedValues() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CastSnip/CastSnipApp.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let start = try #require(text.range(of: "struct CastSnipApp: App {"))
        let body = try #require(text.range(of: "var body: some Scene", range: start.upperBound..<text.endIndex))
        let storedProperties = text[start.upperBound..<body.lowerBound]
        for wrapper in ["@FocusedValue", "@FocusedObject", "@FocusedBinding"] {
            #expect(!storedProperties.contains(wrapper), "\(wrapper) in CastSnipApp re-creates the closure chain behind the hover crash")
        }
        #expect(text.contains("struct EditorMenuCommands: Commands"))
    }
}
