import Testing
import Foundation
import AutoEditTitles
@testable import CastSnip

@MainActor
struct TitleSuggestionsTests {
    let suggestions = [
        TitleSuggester.Suggestion(text: "Mummy Cheese", spoken: "mummy cheese", time: 61, end: 62.4, score: 2),
        TitleSuggester.Suggestion(text: "Saw Talk", spoken: "saw talk", time: 300, end: 300.9, score: 1),
    ]

    @Test func rowsShowTheRangeTheWordsWereSaid() {
        #expect(TitleSuggestionsView.range(suggestions[0]) == "1:01–1:03")
        #expect(TitleSuggestionsView.range(suggestions[1]) == "5:00–5:01")
        let v1 = TitleSuggester.Suggestion(text: "Old", spoken: "old", time: 75.5, score: 0)   // no end in v1 labels
        #expect(TitleSuggestionsView.range(v1) == "1:15–1:16")
    }

    @Test func playbackFramesCoverTheWordsWithSmallPadding() {
        let r = TitleClipPlayer.frames(start: 10, end: 11, sampleRate: 1000, length: 100_000)
        #expect(r.first == 9_900)
        #expect(r.count == 1_350)
        // clamped at both ends of the file
        let edge = TitleClipPlayer.frames(start: 0.05, end: 99.95, sampleRate: 1000, length: 100_000)
        #expect(edge.first == 0)
        #expect(edge.count == 100_000)
    }

    @Test func labelLogStoresEachSuggestionsStartAndEnd() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = TitleSuggestionModel(directory: dir)
        model.present(suggestions, source: .ranker, audioSHA256: "5555666677778888", audioName: "ep.mp3", currentTitle: "")
        model.toggleLike(0)
        let log = try TitleLabelLog.read(model.labelURL(audioSHA256: "5555666677778888"))
        #expect(log.sessions[0].suggestions.map(\.time) == [61, 300])
        #expect(log.sessions[0].suggestions.map(\.end) == [62.4, 300.9])
        #expect(log.sessions[0].liked == [0])
        let raw = try String(contentsOf: model.labelURL(audioSHA256: "5555666677778888"), encoding: .utf8)
        #expect(raw.contains("\"end\""))
    }

    @Test func applyingKeepsEpisodeNumberPrefix() {
        #expect(TitleSuggestionModel.applying("Mummy Cheese", to: "466: Old Name") == "466: Mummy Cheese")
        #expect(TitleSuggestionModel.applying("Mummy Cheese", to: "Old Name") == "Mummy Cheese")
        #expect(TitleSuggestionModel.applying("Mummy Cheese", to: "") == "Mummy Cheese")
    }

    @Test func pickingAndEditingAreRecordedAsLabels() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = TitleSuggestionModel(directory: dir)
        let sha = "feedface00112233445566"
        model.present(suggestions, source: .ranker, audioSHA256: sha, audioName: "ep.mp3", currentTitle: "466: ")
        #expect(model.phase == .ready)

        let title = model.apply(1, to: "466: ")
        #expect(title == "466: Saw Talk")
        var log = try TitleLabelLog.read(model.labelURL(audioSHA256: sha))
        #expect(log.sessions.count == 1)
        #expect(log.sessions[0].pickedIndex == 1)
        #expect(log.sessions[0].outcome == "picked")

        #expect(log.sessions[0].initiallyVisible == 2)
        #expect(log.sessions[0].expanded == false)
        model.showMore()
        model.titleChanged(to: "466: Saw Talk Part Two")
        log = try TitleLabelLog.read(model.labelURL(audioSHA256: sha))
        #expect(log.sessions[0].outcome == "picked_edited")
        #expect(log.sessions[0].finalTitle == "466: Saw Talk Part Two")
        #expect(log.sessions[0].expanded == true)
    }

    @Test func typingInsteadIsRecorded() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = TitleSuggestionModel(directory: dir)
        model.present(suggestions, source: .languageModel, audioSHA256: "abcdabcdabcdabcd", audioName: "ep.mp3", currentTitle: "")
        model.titleChanged(to: "Something Else Entirely")
        let log = try TitleLabelLog.read(model.labelURL(audioSHA256: "abcdabcdabcdabcd"))
        #expect(log.sessions[0].outcome == "typed")
        #expect(log.sessions[0].source == "languageModel")
    }

    @Test func openingAnotherFileClearsSuggestions() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }   // don't leave fixture label files behind
        let model = TitleSuggestionModel(directory: dir)
        model.reset(for: URL(fileURLWithPath: "/tmp/a.mp3"))
        model.present(suggestions, source: .ranker, audioSHA256: "1111222233334444", audioName: "a.mp3", currentTitle: "")
        model.reset(for: URL(fileURLWithPath: "/tmp/b.mp3"))
        #expect(model.suggestions.isEmpty)
        #expect(model.phase == .idle)
    }
}

/// End to end inside the sandboxed test host: on-device transcription of the bundled sample,
/// then ranker suggestions. Skipped when this Mac has no on-device speech model for en-US.
struct TitleTranscriptionSandboxTests {
    @Test func transcribesBundledSampleAndSuggests() async throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CastSnip/Samples/intro.mp3")
        let url = try #require(Bundle.main.url(forResource: "intro", withExtension: "mp3")
            ?? (FileManager.default.fileExists(atPath: source.path) ? source : nil))
        let transcript: TitleTranscript
        do {
            transcript = try await TitleTranscriber.transcribe(url)
        } catch TitleTranscriber.Failure.unsupportedLocale {
            return
        }
        print("sample transcript: \(transcript.words.count) words, \(Int(transcript.duration)) s")
        #expect(transcript.words.count > 10)
        #expect(transcript.duration > 1)
        let suggestions = TitleSuggester(count: 5).rank(transcript)
        #expect(!suggestions.isEmpty)
    }
}
