import Foundation
import Testing
@testable import AutoEditKit
@testable import AutoEditChapters

private func transcript(_ sentences: [(Double, String)], duration: Double = 600) -> ChapterTranscript {
    let phrases = sentences.map { start, text -> ChapterTranscript.Phrase in
        let parts = text.split(separator: " ")
        let words = parts.enumerated().map { i, w in
            ChapterTranscript.Word(text: (i == 0 ? "" : " ") + w, start: start + Double(i) * 0.3, end: start + Double(i) * 0.3 + 0.25)
        }
        return .init(words: words)
    }
    return ChapterTranscript(audioSHA256: "abc", duration: duration, recognizer: "test", locale: "en-US", phrases: phrases)
}

@Suite struct TextAndUnits {
    @Test func tokensMatchPR10Tokenizer() {
        #expect(ChapterText.tokens("What's your Topic, Eric?") == ["what's", "your", "topic", "eric"])
        #expect(ChapterText.tokens("It\u{2019}s 2026.") == ["it's", "2026"])
    }

    @Test func unitsSplitAtSentencesPausesAndOpeners() {
        let t = transcript([(0, "Hello there everyone and welcome."), (2, "This is the show today"), (10, "So my topic is about bees"),
                            (12.0, "and they are very cool honestly so what is next")])
        let units = ChapterUnits.make(t)
        #expect(units.map(\.text).first == "Hello there everyone and welcome.")
        #expect(units.contains { $0.text.hasPrefix("So my topic") })
        // "so what" opener splits once the unit has 4 words
        #expect(units.contains { $0.text.hasPrefix("so what is next") })
    }
}

@Suite struct Selection {
    func model(threshold: Float = 0.5, separation: Double = 60, lookback: Double = 0) -> ChapterModel {
        let names = ChapterFeatures.denseNames
        return ChapterModel(format: "autoedit-chapter-model", formatVersion: 1, modelID: "t", featureVersion: ChapterFeatures.featureVersion,
                            hashBuckets: 8, denseNames: names, weights: [Float](repeating: 0, count: names.count + 8),
                            threshold: threshold, separation: separation, lookback: lookback, anchorRatio: 0.5, minStart: 30)
    }

    func units(_ starts: [Double]) -> [ChapterUnit] {
        starts.map { ChapterUnit(start: $0, end: $0 + 3, text: "this is a long enough sentence number \(Int($0))") }
    }

    @Test func nonMaximumSuppressionKeepsStrongestApart() {
        let u = units([10, 100, 130, 300, 320])
        let picked = ChapterSuggester(model: model()).select(units: u, scores: [0.99, 0.9, 0.95, 0.4, 0.8])
        // 10 s is before minStart; 130 beats 100 (within 60 s); 300 below threshold
        #expect(picked.map { u[$0].start } == [130, 320])
    }

    @Test func lookbackMovesToEarliestCorroboratedStart() {
        let u = units([100, 105, 110])
        let picked = ChapterSuggester(model: model(lookback: 8)).select(units: u, scores: [0.3, 0.7, 0.9])
        #expect(picked.map { u[$0].start } == [105])
    }

    /// What `select` picks and `suggest` returns when only the unit starting at `peak` scores above the threshold.
    func run(_ sentences: [(Double, String)], peak: Double, lookback: Double = 0) -> (picked: [Double], suggested: [ChapterSuggestion]) {
        let units = ChapterUnits.make(transcript(sentences))
        var m = model(separation: 90, lookback: lookback)
        m.weights[0] = 1   // the score follows the first dense value alone
        let dense = units.map { u -> [Float] in
            var row = [Float](repeating: 0, count: ChapterFeatures.denseCount)
            row[0] = u.start == peak ? 3 : -3
            return row
        }
        let f = ChapterFeatures(audioSHA256: "abc", duration: 600, hashBuckets: 8, units: units, dense: dense,
                                sparse: units.map { _ in [Int: Float]() })
        let s = ChapterSuggester(model: m)
        return (s.select(units: units, scores: m.scores(f)).map { units[$0].start }, s.suggest(f))
    }

    @Test func startMovesToTheBeginningOfItsOwnSentence() {
        func talk(before: String = "That was the last of the mail.", head: String = "so moving from follow-up",
                  peak: String = "to topic the city is putting beehives on its roofs.") -> [(Double, String)] {
            [(60, before), (100, head), (104.9, peak), (110, "They start with three buildings in the spring.")]
        }
        // the pause splits the sentence, and a longer lookback still picks its second half
        #expect(run(talk(), peak: 104.9).picked == [104.9])
        #expect(run(talk(), peak: 104.9, lookback: 45).picked == [104.9])
        let moved = run(talk(), peak: 104.9).suggested
        #expect(moved.map { $0.time } == [100])
        #expect(moved.allSatisfy { $0.score > 0.9 })   // the peak's score, not the opening's

        // already the start of a sentence, or no clear start to move to
        for stays in [talk(head: "so moving from follow-up."),
                      talk(peak: "The city is putting beehives on its roofs."),
                      talk(peak: "so the city is putting beehives on its roofs."),
                      talk(before: "that was the last of the mail"),
                      talk(head: "and that's my topic for this week")] {
            let r = run(stays, peak: 104.9)
            #expect(r.picked == [104.9])
            #expect(r.suggested.map { $0.time } == [104.9])
        }
    }

    @Test func startMovesToTheSentenceAfterASignOff() {
        func talk(signOff: String = "Anyway.", middle: String = "Volunteers will look after them.", at time: Double = 127,
                  peak: String = "The council tried this once before and the hives were stolen.") -> [(Double, String)] {
            [(60, "The weather stayed dry all week."), (95, signOff), (96, "All right."),
             (97.3, "The city is putting beehives on its library roofs."), (103, "They start with three buildings in the spring."),
             (115, middle), (time, peak)]
        }
        #expect(run(talk(), peak: 127).picked == [127])
        #expect(run(talk(), peak: 127, lookback: 45).picked == [127])
        #expect(run(talk(), peak: 127).suggested.map { $0.time } == [97.3])

        // topic announcements, "All right." alone, intervening closing remarks, and the lookback limit
        for (stays, peak) in [(talk(peak: "My topic is the council and its stolen hives."), 127.0),
                              (talk(middle: "My topic is the council and its stolen hives."), 127),
                              (talk(signOff: "Good."), 127),
                              (talk(middle: "And that's my story for the week."), 127),
                              (talk(at: 150), 150)] {
            let r = run(stays, peak: peak)
            #expect(r.picked == [peak])
            #expect(r.suggested.map { $0.time } == [peak])
        }
    }

    @Test func sentenceRecoveryRespectsTwoWordOpeners() {
        for opener in ["how about we jump into the next topic?", "my topic is the new rail line.",
                       "my something fun is the new rail line.", "my fun fact is about the new rail line.",
                       "my story is about the new rail line.", "my article is about the new rail line."] {
            let talk: [(Double, String)] = [(60, "The weather stayed dry all week."),
                                            (98.5, "That wraps up the weather"), (100, opener)]
            let units = ChapterUnits.make(transcript(talk))
            #expect(units.map { $0.start } == [60, 98.5, 100])
            let r = run(talk, peak: 100)
            #expect(r.picked == [100])
            #expect(r.suggested.map { $0.time } == [100])
        }
    }

    @Test func movingOnBeginsASentenceAfterAMissingFullStop() {
        let r = run([(90, "The forecast looks good."), (95, "That wraps up the weather"), (100, "moving on to the new rail line.")], peak: 100)
        #expect(r.picked == [100])
        #expect(r.suggested.map { $0.time } == [100])
    }

    @Test func signOffRecoveryKeepsTheShortSubjectOfAnOpeningSentence() throws {
        let talk: [(Double, String)] = [(60, "The weather stayed dry all week."), (95, "Anyway."), (96, "All right."),
                                        (97.3, "The city"), (101, "is putting beehives on its library roofs."),
                                        (127, "The council tried this once before and the hives were stolen.")]
        let units = ChapterUnits.make(transcript(talk))
        try #require(units.map { $0.start } == [60, 95, 96, 97.3, 101, 127])
        #expect(!ChapterFeatures.eligible(units[3]))
        #expect(ChapterFeatures.eligible(units[4]))
        let r = run(talk, peak: 127)
        #expect(r.picked == [127])
        #expect(r.suggested.map { $0.time } == [97.3])

        // A short sentence that ends before the opening is still skipped.
        var separate = talk
        separate[3].1 = "Yes, indeed."
        let s = run(separate, peak: 127)
        #expect(s.picked == [127])
        #expect(s.suggested.map { $0.time } == [101])
    }

    @Test func sentenceRecoveryStopsAfterAnUnpunctuatedSignOff() {
        let ending: [(Double, String)] = [(60, "That finishes the mail.")]
        for signOff in [[(95.0, "Anyway, all right")], [(95.0, "Anyway"), (97.0, "all right")]] {
            let talk = ending + signOff + [(100, "are we ready for the next topic?")]
            let units = ChapterUnits.make(transcript(talk))
            #expect(units.map { $0.start } == [60] + signOff.map { $0.0 } + [100])
            let r = run(talk, peak: 100)
            #expect(r.picked == [100])
            #expect(r.suggested.map { $0.time } == [100])
        }
    }

    @Test func signOffRecoveryRespectsSoMovingOn() {
        let talk: [(Double, String)] = [(60, "The weather stayed dry all week."), (95, "Anyway."), (96, "All right."),
                                        (98, "Thanks for supporting the show."), (110, "So moving on to the new rail line.")]
        let r = run(talk, peak: 110)
        #expect(r.picked == [110])
        #expect(r.suggested.map { $0.time } == [110])

        let later = run(talk + [(127, "The council voted to approve the construction.")], peak: 127)
        #expect(later.picked == [127])
        #expect(later.suggested.map { $0.time } == [127])
    }

    @Test func closingRemarksAreNotStarts() {
        let u = [ChapterUnit(start: 100, end: 103, text: "And that's my topic for this week folks")]
        #expect(ChapterSuggester(model: model()).select(units: u, scores: [0.99]).isEmpty)
    }

    @Test func modelValidationChecksLayout() throws {
        var m = model()
        try m.validate()
        m.weights.removeLast()
        #expect(throws: ChapterError.self) { try m.validate() }
    }

    @Test func bundledModelLoadsAndMatchesThisBuild() throws {
        let m = try ChapterModel.bundled()
        #expect(m.weights.count == ChapterFeatures.denseCount + m.hashBuckets)
        #expect(m.trainingEpisodes.map { Set($0).isDisjoint(with: m.heldOutEpisodes ?? []) } ?? true)
    }
}

@Suite struct FeaturesAndSuggestions {
    @Test func featureRowsHaveTheModelLayout() throws {
        var sentences: [(Double, String)] = []
        for i in 0..<60 { sentences.append((Double(i) * 10, "we are talking about the weather and the clouds today number \(i)")) }
        sentences.append((605, "So my topic this week is about a ransomware gang"))
        for i in 0..<40 { sentences.append((610 + Double(i) * 10, "the ransomware gang encrypted hospital servers again \(i)")) }
        let t = transcript(sentences, duration: 1100)
        let f = try ChapterFeatures.analyze(t, hashBuckets: 64)
        #expect(f.dense.allSatisfy { $0.count == ChapterFeatures.denseCount })
        #expect(f.dense.allSatisfy { $0.allSatisfy(\.isFinite) })
        #expect(f.sparse.allSatisfy { $0.keys.allSatisfy { $0 < 64 } })
        // the topic change shows up as low before/after similarity at the new topic
        let i = f.units.firstIndex { $0.text.hasPrefix("So my topic") }!
        let simIndex = ChapterFeatures.denseNames.firstIndex(of: "simB45A45")!
        let hasEmbedding = ChapterFeatures.denseNames.firstIndex(of: "hasEmbedding")!
        if f.dense[i][hasEmbedding] > 0 {
            #expect(f.dense[i][simIndex] < f.dense[i - 20][simIndex])
        }
    }

    @Test func titlesComeFromTheFollowingStretch() {
        var units: [ChapterUnit] = []
        for i in 0..<30 { units.append(ChapterUnit(start: Double(i) * 10, end: Double(i) * 10 + 5, text: "We talked about the weather and clouds")) }
        units.append(ChapterUnit(start: 300, end: 305, text: "Microsoft patched the Exchange servers"))
        units.append(ChapterUnit(start: 310, end: 315, text: "The Exchange bug let attackers in"))
        let title = ChapterTitler(units: units).title(at: 30)
        #expect(title.contains("Exchange"))
        #expect(!title.contains("Weather"))
    }

    @Test func fnvIsStable() {
        #expect(ChapterFeatures.fnv1a("") == 0xcbf29ce484222325)
        #expect(ChapterFeatures.fnv1a("a") == 0xaf63dc4c8601ec8c)
    }
}

@Suite struct ReviewLabels {
    func log() -> ChapterReviewLog {
        ChapterReviewLog(app: "test", audioSHA256: String(repeating: "ab", count: 32), audioName: "ep.mp3", duration: 1000,
                         modelID: "m", recognizer: "r",
                         suggestions: [ChapterSuggestion(time: 300, score: 0.9, title: "B"), ChapterSuggestion(time: 100, score: 0.8, title: "A"),
                                       ChapterSuggestion(time: 600, score: 0.7, title: "C")],
                         now: Date(timeIntervalSince1970: 0))
    }

    @Test func fileNameIsKeyedBySHA() {
        #expect(ChapterReviewLog.fileName(audioSHA256: String(repeating: "ab", count: 32)) == "chapters-abababababababab.json")
    }

    @Test func roundTrip() throws {
        var s = ChapterReviewSession(log: log())
        let first = s.selected!
        #expect(first.proposedTitle == "A")
        let now = Date(timeIntervalSince1970: 1000)   // whole seconds: ISO 8601 round-trips exactly
        s.nudge(first.id, by: -2.5, now: now)
        s.accept(first.id, title: "Intro story", now: now)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try s.log.write(to: url)
        let back = try ChapterReviewLog.read(url)
        #expect(back == s.log)
        let r = back.records.first { $0.id == first.id }!
        #expect(r.status == .accepted && r.moved && r.finalTime == 97.5 && r.finalTitle == "Intro story")
        #expect(back.counts == ["accepted": 1, "pending": 2])
    }

    @Test func navigationWalksTimeOrderAndSkipsDecided() {
        var s = ChapterReviewSession(log: log())
        #expect(s.selected?.finalTime == 100)
        #expect(s.select(forward: true)?.finalTime == 300)
        s.reject(s.selectedID!)
        #expect(s.select(forward: false)?.finalTime == 100)
        #expect(s.select(forward: true, pendingOnly: true)?.finalTime == 600)
        #expect(s.select(forward: true) == nil)
        s.selectedID = nil
        #expect(s.neighbor(forward: true, from: 350)?.finalTime == 600)
        #expect(s.neighbor(forward: false, from: 350)?.finalTime == 300)
    }

    @Test func moveClampsToEpisode() {
        var s = ChapterReviewSession(log: log())
        let id = s.selectedID!
        s.move(id, to: -5)
        #expect(s.record(id)?.finalTime == 0)
        s.move(id, to: 5000)
        #expect(s.record(id)?.finalTime == 1000)
    }
}

@Suite struct EditedTranscript {
    func plan(rate: Double = 1000, frames: Int64 = 60_000) -> EditPlan {
        EditPlan(sources: [SourceInfo(path: "a", sha256: "aa", sampleRate: rate, frames: frames),
                           SourceInfo(path: "b", sha256: "bb", sampleRate: rate, frames: frames)],
                 settings: AutoEditSettings(), totalFrames: frames)
    }

    @Test func wordsMapToOutputTimeAndCutsAreDropped() {
        var p = plan()
        p.edits = [ReviewEdit(kind: .falseStart, scope: .both, startFrame: 5000, endFrame: 7000, fadeFrames: 10, isEnabled: true),
                   ReviewEdit(kind: .filler, scope: .track(1), startFrame: 9000, endFrame: 9400, fadeFrames: 10, isEnabled: true)]
        p.gaps = [Gap(atFrame: 20_000, lengthFrames: 3000)]
        p.updateSegments()
        let t = Transcript(engine: "e", locale: "en-US", tracks: [
            [TranscriptWord(text: " Hello", start: 1.0, end: 1.4), TranscriptWord(text: " cut", start: 5.5, end: 5.9),
             TranscriptWord(text: " later", start: 21.0, end: 21.5)],
            [TranscriptWord(text: "Yes", start: 2.0, end: 2.3), TranscriptWord(text: " um", start: 9.1, end: 9.3),
             TranscriptWord(text: "right.", start: 10.0, end: 10.4)],
        ])
        let edited = ChapterTranscript(edited: t, plan: p)
        let words = edited.words
        #expect(words.map(\.text) == [" Hello", " Yes", " right.", " later"])   // cut and muted words gone, merged in order
        for (w, src) in zip(words, [(1.0, 1.4), (2.0, 2.3), (10.0, 10.4), (21.0, 21.5)]) {
            #expect(w.start == Double(p.outputFrame(ofSource: Int64(src.0 * 1000))) / 1000)
            #expect(w.end == Double(p.outputFrame(ofSource: Int64(src.1 * 1000))) / 1000)
        }
        #expect(edited.duration == Double(p.outputFrames) / 1000)
        // "Hello"/"Yes" are 0.6 s apart: one phrase; then pauses > 1.2 s split
        #expect(edited.phrases.map(\.text) == ["Hello Yes", "right.", "later"])
    }

    @Test func movedWordsPlayAtTheirDestination() {
        var p = plan()
        p.gaps = [Gap(atFrame: 30_000, lengthFrames: 2000)]
        p.updateSegments()
        let (anchor, offset) = p.anchor(forOutput: 30_200)
        p.moves = [Move(track: 1, startFrame: 10_000, endFrame: 11_000, anchorFrame: anchor, offsetFrames: offset, fadeFrames: 10)]
        p.updateSegments()
        let t = Transcript(engine: "e", locale: "en-US", tracks: [[], [TranscriptWord(text: " moved", start: 10.2, end: 10.6)]])
        let w = ChapterTranscript(edited: t, plan: p).words
        #expect(w.count == 1 && abs(w[0].start - 30.4) < 1e-9 && abs(w[0].end - 30.8) < 1e-9)
    }

    @Test func suggestedMarksAreAnchoredAtTheSuggestionTime() throws {
        var p = plan(frames: 900_000)
        p.tightenCuts = [Cut(startFrame: 100_000, endFrame: 130_000)]
        p.updateSegments()
        // a long two-host conversation with a topic change
        var a: [TranscriptWord] = [], b: [TranscriptWord] = []
        var time = 0.0
        for i in 0..<400 {
            let topic = i < 200 ? ["bees", "honey", "hive", "pollen"] : ["rockets", "orbit", "launch", "mars"]
            let text = (i % 10 == 9 ? " " + topic[i % 4] + "." : " " + topic[i % 4])
            let w = TranscriptWord(text: text, start: time, end: time + 0.3)
            if (i / 20) % 2 == 0 { a.append(w) } else { b.append(w) }
            time += i == 199 ? 3 : 0.4
        }
        let marks = try ChapterSuggester(model: try ChapterModel.bundled())
            .suggestMarks(transcript: Transcript(engine: "e", locale: "en-US", tracks: [a, b]), plan: p)
        for m in marks {
            #expect(m.status == .pending && m.score != nil && m.proposedAnchorFrame == m.anchorFrame)
            #expect(p.outputFrame(of: m) <= p.outputFrames)
        }
    }
}
