//
//  EditorPaletteRenderTests.swift
//  CastSnipTests
//
//  Renders the multitrack editor's lanes and overview strip, with user-added mutes and cuts,
//  moves, room, chapters and a selection, to PNGs in light and dark appearance, so palette
//  changes can be looked at. Runs only when CASTSNIP_PALETTE_RENDER_DIR is set (pass it to
//  xcodebuild as TEST_RUNNER_CASTSNIP_PALETTE_RENDER_DIR=/some/dir).
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import SwiftUI
import Testing
import AutoEditKit
import AutoEditChapters
@testable import CastSnip

@MainActor
struct EditorPaletteRenderTests {
    nonisolated static let outputDir = ProcessInfo.processInfo.environment["CASTSNIP_PALETTE_RENDER_DIR"]

    /// Two 30 s "speech" tracks: noise bursts shaped like phrases, with pauses between.
    private func loadedModel(_ dir: URL) async throws -> MultitrackEditorModel {
        let rate = 8000.0
        // Fixed seed, so two runs render identical pixels (lets a refactor be diffed).
        var state: UInt64 = 0x9E3779B97F4A7C15
        func noise() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int64(bitPattern: state) >> 11) / Float(1 << 52)
        }
        func speech(seed: Double, level: Float) -> [Float] {
            (0..<Int(rate * 30)).map { i in
                let t = Double(i) / rate
                let phrase = max(0, sin(2 * .pi * t / (2.6 + seed)) + 0.25 * sin(2 * .pi * t * 3.1 + seed))
                let syllable = 0.55 + 0.45 * abs(sin(2 * .pi * t * 4.3 + seed))
                return level * Float(phrase * syllable) * noise()
            }
        }
        let a = dir.appendingPathComponent("a.wav"), b = dir.appendingPathComponent("b.wav")
        try AutoEditSession.writeWAV(speech(seed: 0, level: 0.6), rate: rate, to: a)
        try AutoEditSession.writeWAV(speech(seed: 1.3, level: 0.45), rate: rate, to: b)
        let model = MultitrackEditorModel()
        model.savesReviews = false
        model.transcribesInBackground = false
        model.playsAudio = false
        model.importTracks([a, b], restore: false)
        for _ in 0..<200 where model.status != .ready {
            if case .failed(let m) = model.status { Issue.record("import failed: \(m)"); break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try #require(model.status == .ready)
        return model
    }

    private func mark(_ model: MultitrackEditorModel, _ track: Int?, _ start: Double, _ end: Double, _ kind: ReviewEdit.Kind, cut: Bool) {
        model.rangeSelection = .init(track: track, start: start, end: end)
        model.addManual(cut: cut, kind: kind)
    }

    /// Draws through an offscreen hosting view (ImageRenderer can't draw the lanes' AppKit
    /// interaction layer and shows a placeholder instead).
    private func write<V: View>(_ view: V, size: CGSize, dark: Bool, to url: URL) throws {
        let content = view
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: content)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        host.display()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: url)
        window.contentView = nil
    }

    @Test(.enabled(if: outputDir != nil), .timeLimit(.minutes(2)))
    func renderLanesAndOverview() async throws {
        let out = URL(fileURLWithPath: Self.outputDir!, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let prefix = ProcessInfo.processInfo.environment["CASTSNIP_PALETTE_RENDER_PREFIX"] ?? "after"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("palette-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // showTightened is persisted in the app's defaults: put it back afterwards.
        let savedTightened = UserDefaults.standard.object(forKey: "autoEditShowTightened")
        defer {
            if let savedTightened { UserDefaults.standard.set(savedTightened, forKey: "autoEditShowTightened") }
            else { UserDefaults.standard.removeObject(forKey: "autoEditShowTightened") }
        }

        let model = try await loadedModel(dir)
        model.showTightened = true
        model.tighten()   // striped tightened pauses
        for _ in 0..<200 where model.status != .ready { try await Task.sleep(nanoseconds: 50_000_000) }

        // enabled mutes and cuts, plus a skipped filler
        mark(model, 0, 1.0, 1.6, .filler, cut: false)
        mark(model, 1, 2.4, 3.2, .noise, cut: false)
        mark(model, 0, 4.0, 4.7, .cough, cut: false)
        mark(model, 1, 3.5, 3.8, .pop, cut: false)
        mark(model, nil, 5.6, 6.6, .falseStart, cut: true)
        mark(model, nil, 7.4, 8.3, .repeatPhrase, cut: true)
        mark(model, 1, 9.0, 9.8, .manual, cut: false)
        mark(model, 0, 10.4, 11.0, .filler, cut: false)
        if let skipped = model.plan?.edits.last { model.toggle(skipped.id) }

        // a moved clip, and inserted room
        model.rangeSelection = .init(track: 1, start: 12.0, end: 13.0)
        model.moveSelection(toOutput: model.frame(15.0))
        model.playhead = 17.5
        model.rangeSelection = .init(track: nil, start: 0, end: 0.8)
        model.insertGap()

        // chapters: accepted (intro region before it), selected accepted, pending, rejected
        let plan = try #require(model.plan)
        func suggestion(_ seconds: Double, _ keywords: String) -> ChapterMark {
            var m = plan.placing(ChapterMark(anchorFrame: 0, keywords: keywords, status: .pending, score: 0.8, modelID: "test"),
                                 atOutput: model.frame(seconds))
            m.markProposed()
            return m
        }
        model.addChapterSuggestions([suggestion(8.8, "listener mail"), suggestion(14.2, "news"), suggestion(19.5, "wrap up")])
        let pending = model.chapters.filter { $0.status == .pending }
        try #require(pending.count == 3)
        model.playhead = 3.0
        model.addChapterAtPlayhead()   // added after the suggestions, which keep 20 s clear of accepted ones
        let welcome = try #require(model.selectedChapterID)
        let news = try #require(pending.first { $0.keywords == "news" })
        let wrapUp = try #require(pending.first { $0.keywords == "wrap up" })
        model.acceptChapter(news.id)
        model.rejectChapter(wrapUp.id)
        model.renameChapter(welcome, to: "Welcome")
        model.selectChapter(news.id, audition: false)

        model.selectedEditID = model.plan?.edits.first { $0.kind == .falseStart }?.id
        model.rangeSelection = .init(track: 0, start: 19.0, end: 21.0)
        model.viewStart = 0
        model.viewDuration = 22
        model.playhead = 6.2

        for dark in [false, true] {
            let mode = dark ? "dark" : "light"
            model.showTightened = true
            model.viewStart = 0
            model.viewDuration = 22
            try write(TrackLanesView(model: model), size: CGSize(width: 1100, height: 300), dark: dark,
                      to: out.appendingPathComponent("\(prefix)-lanes-\(mode).png"))
            model.showTightened = false   // edited timeline: joins and inserted room
            model.viewStart = 0
            model.viewDuration = model.displayDuration
            try write(TrackLanesView(model: model), size: CGSize(width: 1100, height: 300), dark: dark,
                      to: out.appendingPathComponent("\(prefix)-lanes-edited-\(mode).png"))
            model.viewDuration = 22
            try write(OverviewStrip(model: model), size: CGSize(width: 1100, height: 44), dark: dark,
                      to: out.appendingPathComponent("\(prefix)-overview-\(mode).png"))
        }
    }
}
