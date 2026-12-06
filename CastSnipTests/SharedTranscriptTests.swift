//
//  SharedTranscriptTests.swift
//  CastSnipTests
//
//  "Suggest Titles" uses the window's transcript (ChapterTitlesModel): the editor's mix
//  sidecar, then one carried over to the MP3 encoded from the mix (and kept when that MP3 is
//  saved again with new tags), and a transcript it makes is shared back. Fake audio bytes and
//  an injected transcriber; nothing is recognized, fetched or played.
//

import Foundation
import Testing
import AutoEditKit
import AutoEditTitles
import AutoEditChapters
@testable import CastSnip

@MainActor
struct SharedTranscriptTests {
    static let text = "the lighthouse keepers put solar panels on the coastal lamps and the solar lamps light the coast while keepers watch panels glow every night along the rocky coast"

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shared-tx-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<250 where !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    private func sidecarTranscript() -> ChapterTranscript {
        let words = Self.text.split(separator: " ").enumerated().map { i, w in
            ChapterTranscript.Word(text: " " + w, start: 1 + Double(i) * 0.3, end: 1 + Double(i) * 0.3 + 0.2)
        }
        return ChapterTranscript(audioSHA256: "", duration: 20, recognizer: "editor-test", locale: "en-US",
                                 phrases: [.init(words: Array(words.prefix(14))), .init(words: Array(words.dropFirst(14)))])
    }

    private func models(_ dir: URL, calls: Counter) -> (ChapterTitlesModel, TitleSuggestionModel) {
        let support = dir.appendingPathComponent("AppSupport", isDirectory: true)
        let titles = ChapterTitlesModel(directory: support)
        titles.fetchesArticleTitlesOnAttach = false
        titles.transcriber = { _, _ in calls.add(); throw CancellationError() }
        let suggest = TitleSuggestionModel(directory: support)
        suggest.knownTranscript = { await titles.titleTranscript(for: $0) }
        suggest.transcribed = { titles.adopt($2, url: $0, sha: $1) }
        return (titles, suggest)
    }

    private func suggest(_ m: TitleSuggestionModel, _ url: URL) async throws {
        m.suggest(audio: url, currentTitle: "")
        try await wait { !m.isWorking }
    }

    @Test(.timeLimit(.minutes(1)), .enabled(if: TestHost.hasLexicalTagger, "needs on-device linguistic assets (missing in the iPad simulator)")) func suggestTitlesUsesTheMixSidecarAndFollowsTheEncodedMP3() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let calls = Counter()
        let (titles, model) = models(dir, calls: calls)
        model.transcriber = { _, _ in calls.add(); throw CancellationError() }

        // Mix & Finish: the mix with the editor's transcript beside it
        let mix = dir.appendingPathComponent("mostlysecurity468.wav")
        try Data("mixed audio".utf8).write(to: mix)
        try sidecarTranscript().write(to: ChapterSidecar.transcriptURL(forMix: mix))
        titles.open(url: mix, duration: 20)
        try await suggest(model, mix)
        #expect(calls.value == 0, "no second transcription")
        #expect(model.phase == .ready && !model.suggestions.isEmpty)
        #expect(model.suggestions.allSatisfy { $0.time >= 1 && $0.end <= 20 }, "word times kept")

        // ⌘S encodes the mix to an MP3 (new bytes, same audio): the transcript goes with it
        let mp3 = dir.appendingPathComponent("mostlysecurity468.mp3")
        try Data("encoded mp3".utf8).write(to: mp3)
        try await titles.carryOver(from: mix, to: mp3)
        titles.open(url: mp3, duration: 20.03)
        try await suggest(model, mp3)
        #expect(calls.value == 0)
        #expect(model.phase == .ready)

        // the MP3 saved again with new tags, reopened in a fresh window: still no transcription
        try Data("encoded mp3 + new tags".utf8).write(to: mp3)
        let (again, model2) = models(dir, calls: calls)
        model2.transcriber = { _, _ in calls.add(); throw CancellationError() }
        again.open(url: mp3, duration: 20.03)
        try await suggest(model2, mp3)
        #expect(calls.value == 0)
        #expect(model2.phase == .ready)
    }

    @Test(.timeLimit(.minutes(1))) func aTranscriptSuggestTitlesMakesIsSharedWithTheWindow() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let calls = Counter()
        let (titles, model) = models(dir, calls: calls)
        let tx = TitleTranscript(engine: "fake", duration: 20, words: Self.text.split(separator: " ").enumerated().map { i, w in
            TitleTranscript.Word(text: String(w), start: 1 + Double(i) * 0.3, end: 1.2 + Double(i) * 0.3, segment: 0)
        })
        model.transcriber = { _, _ in calls.add(); return tx }
        let audio = dir.appendingPathComponent("episode.mp3")
        try Data("standalone".utf8).write(to: audio)
        titles.open(url: audio, duration: 20)
        try await suggest(model, audio)
        #expect(calls.value == 1)
        #expect(titles.transcript != nil && titles.transcriptSource == "suggest-titles", "chapter titles and summary get it")
        try await suggest(model, audio)
        #expect(calls.value == 1, "cached")
    }

    @Test func chapterTranscriptConvertsWordForWord() {
        let t = TitleTranscript(chapterTranscript: sidecarTranscript())
        #expect(t.words.count == Self.text.split(separator: " ").count)
        #expect(t.words.first?.text == "the" && t.words.first?.start == 1 && t.words.first?.end == 1.2)
        #expect(Set(t.words.map(\.segment)) == [0, 1])
        #expect(t.duration == 20)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}
