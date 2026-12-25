import AutoEditKit
import Testing
import Foundation
import AVFoundation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import CastSnip

struct SilenceDetectorTests {

    @Test func defaultThresholdsMatchForecastStyleGaps() {
        #expect(SilenceDetector.defaultThresholdDb == -40)
        #expect(SilenceDetector.defaultDurationSeconds == 3)
    }

    @Test func mergesConsecutiveSilentWindowsLongerThanThreshold() {
        let windows = [
            SilenceDetector.Window(start: 0, end: 1, peakDb: -50),
            SilenceDetector.Window(start: 1, end: 2, peakDb: -45),
            SilenceDetector.Window(start: 2, end: 3, peakDb: -12),
            SilenceDetector.Window(start: 3, end: 7, peakDb: -60),
        ]

        let ranges = SilenceDetector.ranges(in: windows)

        #expect(ranges == [SilenceDetector.Range(start: 3, end: 7)])
    }

    @Test func ignoresSilenceShorterThanDuration() {
        let windows = [
            SilenceDetector.Window(start: 0, end: 1.5, peakDb: -80),
            SilenceDetector.Window(start: 1.5, end: 2.5, peakDb: -12),
        ]

        #expect(SilenceDetector.ranges(in: windows).isEmpty)
    }

    @Test func treatsPeakAtThresholdAsNotSilent() {
        let windows = [
            SilenceDetector.Window(start: 0, end: 5, peakDb: -40),
        ]

        #expect(SilenceDetector.ranges(in: windows).isEmpty)
    }

    @Test func respectsCustomThresholdAndDuration() {
        let windows = [
            SilenceDetector.Window(start: 0, end: 1, peakDb: -30),
        ]

        #expect(SilenceDetector.ranges(in: windows, thresholdDb: -20, durationSeconds: 0.5) == [
            SilenceDetector.Range(start: 0, end: 1),
        ])
        #expect(SilenceDetector.ranges(in: windows, thresholdDb: -40, durationSeconds: 0.5).isEmpty)
    }

    @Test func warningMessageIsNilWhenNoRanges() {
        #expect(SilenceDetector.warningMessage(for: []) == nil)
    }

    @Test func warningMessageListsLongGaps() {
        let message = SilenceDetector.warningMessage(for: [
            SilenceDetector.Range(start: 10, end: 16),
        ])

        #expect(message?.contains("10") == true)
        #expect(message?.contains("16") == true)
        #expect(message?.contains("6") == true)
    }

    @Test func detectFindsLongSilenceInSyntheticWAV() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-silence-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }

        try ProductionAudioFixtures.writeWAV(to: url, duration: 1.2) { index, _ in
            index < 44_100 ? 0 : 0.4
        }

        let file = try AVAudioFile(forReading: url)
        let ranges = try SilenceDetector.detect(in: file, thresholdDb: -40, durationSeconds: 0.6)

        #expect(ranges.count == 1)
        #expect(ranges[0].duration >= 0.6)
        #expect(ranges[0].start < 0.2)
    }
}

struct PodcastEncoderTests {

    @Test func preferredToolIsInProcessLAME() {
        #expect(PodcastEncoder.preferredTool() == .lameInProcess)
    }

    @Test func defaultEncodeWritesMP3ViaInProcessLAME() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-encode-mp3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("tone.wav")
        try ProductionAudioFixtures.writeSineWAV(to: input, duration: 0.4)
        let requested = directory.appendingPathComponent("episode.mp3")

        var progressValues: [Double] = []
        let written = try await PodcastEncoder.encode(
            from: input,
            to: requested,
            progress: { progressValues.append($0) }
        )

        #expect(written.pathExtension == "mp3")
        #expect(FileManager.default.fileExists(atPath: written.path))
        let data = try Data(contentsOf: written)
        #expect(data.count > 128)
        #expect(progressValues.contains { $0 == 0 || $0 > 0 })
        #expect(progressValues.contains { $0 >= 1 })
        #expect(progressValues.allSatisfy { $0 >= 0 && $0 <= 1 })
    }

    @Test func normalizingEncodesACopyAtTheTargetAndLeavesTheSourceAlone() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-encode-loudness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("tone.wav")
        try ProductionAudioFixtures.writeWAV(to: input, duration: 3) { index, rate in
            Float(0.05 * sin(2 * Double.pi * 1000 * Double(index) / rate))
        }
        let original = try Data(contentsOf: input)
        let before = try #require(try Loudness.measure(input, channels: 2).integrated)
        #expect(abs(before - -26) < 0.1)

        // What the encoder is given, without and with a target.
        var given: [(url: URL, loudness: Double?)] = []
        for loudness in [nil, EncodeLoudness.lufs16] {
            _ = try await PodcastEncoder.encode(
                from: input,
                to: directory.appendingPathComponent("unused.mp3"),
                includeTags: false,
                loudness: loudness,
                encoder: { source, _, _ in given.append((source, try Loudness.measure(source).integrated)) }
            )
        }
        try #require(given.count == 2)
        #expect(given[0].url == input)
        #expect(given[1].url != input)
        let normalized = try #require(given[1].loudness)
        #expect(abs(normalized - -16) < 0.1)
        #expect(!FileManager.default.fileExists(atPath: given[1].url.path))

        for (channels, loudness) in [(EncodeChannels.stereo, EncodeLoudness.lufs16), (.mono, .lufs19)] {
            let written = try await PodcastEncoder.encode(
                from: input,
                to: directory.appendingPathComponent("\(channels.rawValue).mp3"),
                includeTags: false,
                channels: channels,
                loudness: loudness
            )
            let after = try #require(try Loudness.measure(written).integrated)
            #expect(abs(after - Double(loudness.rawValue)) < 0.5)
        }
        #expect(try Data(contentsOf: input) == original)
    }

    @Test func loudnessTextShowsBothValuesOrADash() {
        #expect(EncodeCopy.loudness(Loudness(integrated: -16.04, truePeak: -1.23)) == "-16.0 LUFS, peak -1.2 dBTP")
        #expect(EncodeCopy.loudness(Loudness(integrated: nil, truePeak: -.infinity)) == "—")
        #expect(EncodeCopy.loudness(nil) == "—")
    }

    @Test func loudnessTextKeepsThePeakOfAudioTooShortToGate() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-short-tone-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try ProductionAudioFixtures.writeSineWAV(to: url, duration: 0.3)

        let measured = try Loudness.measure(url)
        try #require(measured.integrated == nil)
        try #require(abs(measured.truePeak) < 0.1)
        #expect(EncodeCopy.loudness(measured) == String(format: "— LUFS, peak %.1f dBTP", measured.truePeak))
        #expect(EncodeCopy.loudness(Loudness(integrated: nil, truePeak: -0.3)) == "— LUFS, peak -0.3 dBTP")
    }

    @Test func normalizedMP3EncodeRejectsTheOriginalRecordingAndItsLinks() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-encode-source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let wav = directory.appendingPathComponent("tone.wav")
        try ProductionAudioFixtures.writeWAV(to: wav, duration: 1) { index, rate in
            Float(0.05 * sin(2 * Double.pi * 1000 * Double(index) / rate))
        }
        let input = directory.appendingPathComponent("tone.mp3")
        try await PodcastEncoder.encode(from: wav, to: input, includeTags: false)
        let original = try Data(contentsOf: input)
        let loudness = try #require(try Loudness.measure(input).integrated)
        try #require(loudness < -20)
        let symlink = directory.appendingPathComponent("symlink.mp3")
        let hardLink = directory.appendingPathComponent("hard-link.mp3")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: input)
        try FileManager.default.linkItem(at: input, to: hardLink)

        for destination in [input, symlink, hardLink] {
            try #require(try Data(contentsOf: destination) == original)
            var encoderCalled = false
            let error = await #expect(throws: PodcastEncoder.EncodeError.self) {
                try await PodcastEncoder.encode(
                    from: input, to: destination, includeTags: false, loudness: .lufs16,
                    encoder: { _, _, _ in encoderCalled = true }
                )
            }
            #expect(error?.errorDescription?.contains("original recording") == true)
            #expect(!encoderCalled)
            #expect(try Data(contentsOf: input) == original)
            #expect(try Data(contentsOf: destination) == original)
        }
    }

    @Test func normalizedAACFallbackRejectsTheOriginalRecording() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-encode-fallback-source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let wav = directory.appendingPathComponent("tone.wav")
        try ProductionAudioFixtures.writeWAV(to: wav, duration: 1) { index, rate in
            Float(0.05 * sin(2 * Double.pi * 1000 * Double(index) / rate))
        }
        let requested = directory.appendingPathComponent("tone.mp3")
        let input = try await PodcastEncoder.encode(from: wav, to: requested, using: .aacM4A, includeTags: false)
        try #require(input == requested.deletingPathExtension().appendingPathExtension("m4a"))
        let original = try Data(contentsOf: input)
        let loudness = try #require(try Loudness.measure(input, channels: 2).integrated)
        try #require(loudness < -20)

        // An MP3 with the same base name is safe if LAME succeeds.
        let mp3 = try await PodcastEncoder.encode(from: input, to: requested, includeTags: false, loudness: .lufs16)
        #expect(mp3 == requested)
        #expect(try Data(contentsOf: input) == original)

        var lameAttempted = false
        let fallbackError = await #expect(throws: PodcastEncoder.EncodeError.self) {
            try await PodcastEncoder.encode(
                from: input, to: requested, includeTags: false, loudness: .lufs16,
                encoder: { _, _, _ in
                    lameAttempted = true
                    throw PodcastEncoder.EncodeError.failed("injected LAME failure")
                }
            )
        }
        #expect(lameAttempted)
        #expect(fallbackError?.errorDescription?.contains("original recording") == true)
        #expect(try Data(contentsOf: input) == original)

        let explicitError = await #expect(throws: PodcastEncoder.EncodeError.self) {
            try await PodcastEncoder.encode(from: input, to: requested, using: .aacM4A,
                                            includeTags: false, loudness: .lufs16)
        }
        #expect(explicitError?.errorDescription?.contains("original recording") == true)
        #expect(try Data(contentsOf: input) == original)
    }

    @Test func defaultEncodeWarnsAboutOmittedTagsAfterAACFallback() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-encode-lame-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("tone.wav")
        try ProductionAudioFixtures.writeSineWAV(to: input, duration: 0.4)
        let requested = directory.appendingPathComponent("episode.mp3")

        let podcast = Podcast()
        podcast.title = "Example Show"
        podcast.episode = "Example Episode"

        var progressValues: [Double] = []
        let written = try await PodcastEncoder.encode(
            from: input,
            to: requested,
            tagging: podcast,
            includeTags: false,
            encoder: { _, _, _ in
                throw PodcastEncoder.EncodeError.failed("injected LAME failure")
            },
            progress: { progressValues.append($0) }
        )

        #expect(written.pathExtension == "m4a")
        #expect(FileManager.default.fileExists(atPath: written.path))
        #expect(progressValues.contains { $0 == 0 || $0 > 0 })
        #expect(progressValues.contains { $0 >= 1 })
        #expect(progressValues.allSatisfy { $0 >= 0 && $0 <= 1 })

        let asset = AVURLAsset(url: written)
        let id3Metadata = try await asset.loadMetadata(for: .id3Metadata)
        let commonMetadata = try await asset.load(.commonMetadata)
        #expect(id3Metadata.isEmpty)
        #expect(!commonMetadata.contains { $0.commonKey == .commonKeyAlbumName || $0.commonKey == .commonKeyTitle })

        let message = try #require(EncodeCopy.aacFallbackMessage(for: written))
        #expect(message.contains("omits Show, Episode, and other episode tags"))
        #expect(EncodeCopy.aacFallbackMessage(for: requested) == nil)
    }

    @Test func aacFallbackWritesM4AAndReportsProgress() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-encode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("tone.wav")
        try ProductionAudioFixtures.writeSineWAV(to: input, duration: 0.4)
        let requested = directory.appendingPathComponent("episode.mp3")

        var progressValues: [Double] = []
        let written = try await PodcastEncoder.encode(
            from: input,
            to: requested,
            using: .aacM4A,
            progress: { progressValues.append($0) }
        )

        #expect(written.pathExtension == "m4a")
        #expect(FileManager.default.fileExists(atPath: written.path))
        #expect(progressValues.contains { $0 == 0 || $0 > 0 })
        #expect(progressValues.contains { $0 >= 1 })
        #expect(progressValues.allSatisfy { $0 >= 0 && $0 <= 1 })
    }

    @Test func lameEncodeWritesShowChaptersAndImages() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-encode-tags-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("tone.wav")
        try ProductionAudioFixtures.writeSineWAV(to: input, duration: 0.4)
        let requested = directory.appendingPathComponent("episode.mp3")

        let cover = encodeTestImage(.red)
        let chapterArt = encodeTestImage(.blue)
        let podcast = Podcast()
        podcast.title = "Mostly Security"
        podcast.episode = "329: Cool"
        podcast.artist = "Ciretose"
        podcast.summary = "Show notes"
        podcast.durationInMillis = 400
        podcast.logo = cover
        let intro = Chapter(title: "Intro", url: "https://example.com/intro", startTime: 0, endTime: 200, podcastDuration: 400)
        intro.image = chapterArt
        podcast.chapters = [
            intro,
            Chapter(title: "Interview", startTime: 200, endTime: 400, podcastDuration: 400),
        ]

        let written = try await PodcastEncoder.encode(from: input, to: requested, tagging: podcast)

        let frames = try ID3Parser.readFrames(from: Data(contentsOf: written))
        let texts = Dictionary(uniqueKeysWithValues: frames.compactMap { frame -> (String, String)? in
            guard ["TALB", "TPE2", "TIT1", "TIT2", "TPE1"].contains(frame.name) else { return nil }
            return (frame.name, ID3Parser.decodeTextFrameBody(frame.body))
        })
        #expect(texts["TALB"] == "Mostly Security")
        #expect(texts["TPE2"] == "Mostly Security")
        #expect(texts["TIT1"] == "Mostly Security")
        #expect(texts["TIT2"] == "329: Cool")
        #expect(texts["TPE1"] == "Ciretose")
        #expect(frames.contains { $0.name == "APIC" })
        #expect(frames.contains { $0.name == "CTOC" })

        let chapters = frames.filter { $0.name == "CHAP" }.map { Chapter(data: $0.body, podcastDuration: 400) }.sorted()
        #expect(chapters.map(\.title) == ["Intro", "Interview"])
        #expect(chapters[0].url == "https://example.com/intro")
        #expect(chapters[0].image != nil)
        #expect(chapters[1].startTime == 200)
    }

    @Test func lameEncodeOmitsTagsWhenAsked() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-encode-notags-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("tone.wav")
        try ProductionAudioFixtures.writeSineWAV(to: input, duration: 0.4)
        let requested = directory.appendingPathComponent("episode.mp3")

        let podcast = Podcast()
        podcast.title = "Should Not Appear"
        podcast.chapters = [Chapter(title: "Intro", startTime: 0, endTime: 400, podcastDuration: 400)]

        let written = try await PodcastEncoder.encode(
            from: input,
            to: requested,
            tagging: podcast,
            includeTags: false
        )
        let data = try Data(contentsOf: written)
        #expect(data.count > 128)
        #expect(!data.starts(with: Data("ID3".utf8)))
    }

    @Test @MainActor
    func encodeWithTagsThenReopenKeepsShowAndEpisode() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-encode-roundtrip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("tone.wav")
        try ProductionAudioFixtures.writeSineWAV(to: input, duration: 0.4)
        let requested = directory.appendingPathComponent("episode.mp3")

        let edited = AudioFile()
        await edited.loadPodcast(from: input)
        edited.getTitle().wrappedValue = "Mostly Security"
        edited.getEpisode().wrappedValue = "329: Cool"

        let written = try await PodcastEncoder.encode(
            from: input, to: requested, tagging: edited.podcast, includeTags: true
        )
        #expect(written.pathExtension == "mp3")

        // Encode reloads the written file into the same document.
        await edited.loadPodcast(from: written)
        #expect(edited.podcast.title == "Mostly Security")
        #expect(edited.podcast.episode == "329: Cool")

        let reopened = AudioFile()
        await reopened.loadPodcast(from: written)
        #expect(reopened.podcast.title == "Mostly Security")
        #expect(reopened.podcast.episode == "329: Cool")
    }

    @Test @MainActor
    func encodeWithTagsThenReopenKeepsNonASCIIShowAndEpisode() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-encode-roundtrip-utf8-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("tone.wav")
        try ProductionAudioFixtures.writeSineWAV(to: input, duration: 0.4)
        let requested = directory.appendingPathComponent("episode.mp3")

        let podcast = Podcast()
        podcast.title = "Café Sécurité"
        podcast.episode = "329: Señor’s “Cool” Show"
        let written = try await PodcastEncoder.encode(
            from: input, to: requested, tagging: podcast, includeTags: true
        )

        let reopened = AudioFile()
        await reopened.loadPodcast(from: written)
        #expect(reopened.podcast.title == "Café Sécurité")
        #expect(reopened.podcast.episode == "329: Señor’s “Cool” Show")
    }

    @Test func lameFailureWithTagsOnThrowsInsteadOfWritingUntaggedAAC() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-encode-tags-lame-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("tone.wav")
        try ProductionAudioFixtures.writeSineWAV(to: input, duration: 0.4)
        let requested = directory.appendingPathComponent("episode.mp3")

        let podcast = Podcast()
        podcast.title = "Mostly Security"
        podcast.episode = "329: Cool"

        // AAC export can also throw EncodeError, so check the injected error message.
        let error = await #expect(throws: PodcastEncoder.EncodeError.self) {
            try await PodcastEncoder.encode(
                from: input,
                to: requested,
                tagging: podcast,
                includeTags: true,
                encoder: { _, _, _ in
                    throw PodcastEncoder.EncodeError.failed("injected LAME failure")
                }
            )
        }
        #expect(error?.errorDescription == "injected LAME failure")
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("episode.m4a").path))
    }
}

struct AircheckExporterTests {

    @Test func exportsOnlyTheSelectedChapterWhenOneIsSelected() {
        let selected = Chapter(title: "Acme Ad", startTime: 4_000, endTime: 8_000)
        let other = Chapter(title: "Talk", startTime: 8_000, endTime: 12_000)

        let exported = AircheckExporter.chaptersToExport(selected: selected, all: [selected, other])
        #expect(exported.count == 1)
        #expect(exported[0] === selected)
    }

    @Test func exportsEveryTitledChapterWhenNothingIsSelected() {
        let ad = Chapter(title: "Acme Ad", startTime: 0, endTime: 4_000)
        let untitled = Chapter(title: "   ", startTime: 4_000, endTime: 8_000)
        let sponsor = Chapter(title: "Sponsor", startTime: 8_000, endTime: 12_000)

        let exported = AircheckExporter.chaptersToExport(selected: nil, all: [ad, untitled, sponsor])

        #expect(exported.map(\.title) == ["Acme Ad", "Sponsor"])
    }

    @Test func exportsEverySelectedChapterWhenSeveralAreSelected() {
        let ad = Chapter(title: "Acme Ad", startTime: 0, endTime: 4_000)
        let talk = Chapter(title: "Talk", startTime: 4_000, endTime: 8_000)
        let sponsor = Chapter(title: "Sponsor", startTime: 8_000, endTime: 12_000)

        let exported = AircheckExporter.chaptersToExport(
            selected: [sponsor, ad],
            all: [ad, talk, sponsor]
        )

        #expect(exported.map(\.title) == ["Acme Ad", "Sponsor"])
    }

    @Test func emptySelectedArrayExportsEveryTitledChapter() {
        let ad = Chapter(title: "Acme Ad", startTime: 0, endTime: 4_000)
        let untitled = Chapter(title: "   ", startTime: 4_000, endTime: 8_000)
        let sponsor = Chapter(title: "Sponsor", startTime: 8_000, endTime: 12_000)

        let exported = AircheckExporter.chaptersToExport(
            selected: [Chapter](),
            all: [ad, untitled, sponsor]
        )

        #expect(exported.map(\.title) == ["Acme Ad", "Sponsor"])
    }

    @Test func filenameUsesSanitizedTitleAndStartTime() {
        let chapter = Chapter(title: "Acme / Ads:30?", startTime: 12_000, endTime: 18_000)
        let name = AircheckExporter.filename(for: chapter)

        #expect(!name.contains("/"))
        #expect(!name.contains(":"))
        #expect(!name.contains("?"))
        #expect(name.contains("12000"))
        #expect(name.hasSuffix(".wav"))
    }

    @Test func writesOneWAVPerChapterTimeRange() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-aircheck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appendingPathComponent("source.wav")
        try ProductionAudioFixtures.writeSineWAV(to: source, duration: 2)

        let chapter = Chapter(title: "Midroll", startTime: 500, endTime: 1_500)
        let urls = try await AircheckExporter.export(
            from: source,
            chapters: [chapter],
            to: directory
        )

        #expect(urls.count == 1)
        #expect(FileManager.default.fileExists(atPath: urls[0].path))

        let exported = try AVAudioFile(forReading: urls[0])
        let seconds = Double(exported.length) / exported.processingFormat.sampleRate
        #expect(abs(seconds - 1.0) < 0.15)
    }

    @Test func writesOneWAVForEachSelectedChapter() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-aircheck-multi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appendingPathComponent("source.wav")
        try ProductionAudioFixtures.writeSineWAV(to: source, duration: 3)

        let intro = Chapter(title: "Intro", startTime: 0, endTime: 500)
        let midroll = Chapter(title: "Midroll", startTime: 500, endTime: 1_500)
        let closer = Chapter(title: "Closer", startTime: 1_500, endTime: 2_500)
        let chapters = AircheckExporter.chaptersToExport(
            selected: [midroll, closer],
            all: [intro, midroll, closer]
        )
        let urls = try await AircheckExporter.export(
            from: source,
            chapters: chapters,
            to: directory
        )

        #expect(urls.count == 2)
        #expect(urls.map(\.lastPathComponent).sorted() == [
            AircheckExporter.filename(for: closer),
            AircheckExporter.filename(for: midroll)
        ].sorted())
        for url in urls {
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test func stopsWhenTheTaskIsCancelled() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-aircheck-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.wav")
        try ProductionAudioFixtures.writeSineWAV(to: source, duration: 2)
        let chapter = Chapter(title: "Midroll", startTime: 0, endTime: 1_500)

        let export = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AircheckExporter.export(from: source, chapters: [chapter], to: directory)
        }
        await #expect(throws: CancellationError.self) { _ = try await export.value }
    }

    @Test @MainActor func clipsFolderAppearsOnlyWhenEveryClipIsWritten() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("castsnip-aircheck-folder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let basename = String(repeating: "a", count: 220)
        let source = directory.appendingPathComponent(basename + ".wav")
        try ProductionAudioFixtures.writeSineWAV(to: source, duration: 3)
        let midroll = Chapter(title: "Midroll", startTime: 500, endTime: 1_500)
        let closer = Chapter(title: "Closer", startTime: 1_500, endTime: 2_500)
        let stagingRoot = directory.appendingPathComponent("Staging", isDirectory: true)
        let folder = directory.appendingPathComponent(basename + " Clips", isDirectory: true)

        let staged = try await AircheckExporter.stageFolder(from: source, chapters: [midroll, closer], in: stagingRoot)
        defer { staged.discard() }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        let clips = try staged.publish(to: folder)
        #expect(clips.map(\.lastPathComponent) == [AircheckExporter.filename(for: midroll),
                                                  AircheckExporter.filename(for: closer)])
        for clip in clips {
            #expect(clip.deletingLastPathComponent().path == folder.path)
            #expect(FileManager.default.fileExists(atPath: clip.path))
        }

        let stopped = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let attempt = try await AircheckExporter.stageFolder(from: source, chapters: [midroll, closer], in: stagingRoot)
            attempt.discard()
        }
        await #expect(throws: CancellationError.self) { _ = try await stopped.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: stagingRoot.path).isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(Set(names) == ["Staging", folder.lastPathComponent, source.lastPathComponent])
    }

    @Test @MainActor func cancellationAfterWritingPreventsPublication() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory
            .appendingPathComponent("castsnip-aircheck-late-cancel-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let source = directory.appendingPathComponent("source.wav")
        try ProductionAudioFixtures.writeSineWAV(to: source, duration: 1)
        let chapter = Chapter(title: "Intro", startTime: 0, endTime: 500)
        let stagingRoot = directory.appendingPathComponent("Staging", isDirectory: true)
        let folder = directory.appendingPathComponent("show Clips", isDirectory: true)

        let stopped = Task { @MainActor in
            let attempt = try await AircheckExporter.stageFolder(from: source, chapters: [chapter], in: stagingRoot)
            defer { attempt.discard() }
            withUnsafeCurrentTask { $0?.cancel() }
            return try attempt.publish(to: folder)
        }

        await #expect(throws: CancellationError.self) { _ = try await stopped.value }
        #expect(!files.fileExists(atPath: folder.path))
        #expect(try files.contentsOfDirectory(atPath: stagingRoot.path).isEmpty)
    }

    @Test @MainActor func launchCleanupRemovesOnlyThePrivateStagingFolder() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory
            .appendingPathComponent("castsnip-aircheck-abandoned-\(UUID().uuidString)", isDirectory: true)
        defer { try? files.removeItem(at: directory) }
        let stagingRoot = directory.appendingPathComponent("Staging", isDirectory: true)
        let exports = ExportsFolder.url
        let abandoned = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: abandoned, withIntermediateDirectories: true)
        try Data([1]).write(to: abandoned.appendingPathComponent("clip.wav"))
        try files.createDirectory(at: exports, withIntermediateDirectories: true)

        // A source named like an encoder's temporary file publishes a folder with a matching name.
        let basename = ".partial-\(UUID().uuidString)-show"
        let source = directory.appendingPathComponent(basename + ".wav")
        try ProductionAudioFixtures.writeSineWAV(to: source, duration: 1)
        let chapter = Chapter(title: "Intro", startTime: 0, endTime: 500)
        let staged = try await AircheckExporter.stageFolder(from: source, chapters: [chapter], in: stagingRoot)
        defer { staged.discard() }
        let clipsFolder = exports.appendingPathComponent(basename + " Clips", isDirectory: true)
        let clips = try staged.publish(to: clipsFolder)
        defer { try? files.removeItem(at: clipsFolder) }
        let clip = try #require(clips.first)

        let lookalike = exports.appendingPathComponent(".partial-\(UUID().uuidString)-show Clips 2", isDirectory: true)
        try files.createDirectory(at: lookalike, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: lookalike) }
        let lookalikeClip = lookalike.appendingPathComponent("clip.wav")
        try Data([1]).write(to: lookalikeClip)
        let partialEncode = exports.appendingPathComponent(".partial-\(UUID().uuidString)-show.mp3")
        try Data([1]).write(to: partialEncode)
        defer { try? files.removeItem(at: partialEncode) }

        AircheckExporter.removeAbandonedAttempts(in: stagingRoot)

        #expect(!files.fileExists(atPath: stagingRoot.path))
        #expect(clip.deletingLastPathComponent().path == clipsFolder.path)
        #expect(files.fileExists(atPath: clip.path))
        #expect(files.fileExists(atPath: lookalikeClip.path))
        #expect(files.fileExists(atPath: partialEncode.path))
    }

    @Test @MainActor func restartStopsWhenTheSourceNowHoldsOtherAudio() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory
            .appendingPathComponent("castsnip-aircheck-replaced-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let source = directory.appendingPathComponent("show.wav")
        try ProductionAudioFixtures.writeSineWAV(to: source, duration: 3)

        await #expect(throws: AircheckExporter.ExportError.sourceChanged) {
            _ = try await restartExport(from: source, in: directory) { _ in
                let replacement = directory.appendingPathComponent("replacement.wav")
                try ProductionAudioFixtures.writeWAV(to: replacement, duration: 3) { index, rate in
                    Float(sin(2 * Double.pi * 220 * Double(index) / rate))
                }
                try Data(contentsOf: replacement).write(to: source, options: .atomic)
            }
        }
        #expect(!files.fileExists(atPath: directory.appendingPathComponent("Clips").path))
    }

    @Test @MainActor func restartAfterImmediateExpiryCanStillExportAnUnchangedSource() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory
            .appendingPathComponent("castsnip-aircheck-expired-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let source = directory.appendingPathComponent("show.wav")
        try ProductionAudioFixtures.writeSineWAV(to: source, duration: 3)

        let clips = try await restartExport(from: source, in: directory) { _ in }

        let clip = try #require(clips.first)
        #expect(files.fileExists(atPath: clip.path))
    }

    @Test @MainActor func restartRejectsAnInPlaceTruncation() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory
            .appendingPathComponent("castsnip-aircheck-truncated-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let source = directory.appendingPathComponent("show.wav")
        try ProductionAudioFixtures.writeSineWAV(to: source, duration: 3)

        await #expect(throws: AircheckExporter.ExportError.sourceChanged) {
            _ = try await restartExport(from: source, in: directory) { _ in
                let writer = try FileHandle(forWritingTo: source)
                try writer.truncate(atOffset: 0)
                try writer.close()
            }
        }
        #expect(!files.fileExists(atPath: directory.appendingPathComponent("Clips").path))
    }

    @Test(arguments: [false, true])
    @MainActor func restartAcceptsChapterTagChangesOnlyFromTheAppsSave(appSaved: Bool) async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory
            .appendingPathComponent("castsnip-aircheck-retagged-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let source = directory.appendingPathComponent("show.mp3")
        let sample = try #require(Bundle.main.url(forResource: "intro", withExtension: "mp3"))
        let audio = try Data(contentsOf: sample)
        let before = Podcast()
        before.chapters = [Chapter(title: "Intro", startTime: 0, endTime: 500)]
        try ID3Writer.taggedMP3(from: audio, podcast: before).write(to: source)
        let original = try Data(contentsOf: source)
        let after = Podcast()
        after.chapters = [Chapter(title: "Intro", startTime: 0, endTime: 1_000)]
        let rewrite: (AircheckExporter.FolderExport) throws -> Void = { export in
            let tag = try ID3Writer.write(podcast: after, from: source, to: source)
            if appSaved { export.didSaveTags(tag, to: source) }
            let rewritten = try Data(contentsOf: source)
            #expect(rewritten != original)
            #expect(ID3Writer.mpegAudioPayload(from: rewritten) == ID3Writer.mpegAudioPayload(from: original))
        }

        if appSaved {
            let export = try AircheckExporter.FolderExport(from: source, chapters: after.chapters)
            try rewrite(export)
            _ = try await export.openVerifiedSource(restarting: true)
        } else {
            await #expect(throws: AircheckExporter.ExportError.sourceChanged) {
                _ = try await restartExport(from: source, chapters: before.chapters, in: directory, rewrite)
            }
            #expect(!files.fileExists(atPath: directory.appendingPathComponent("Clips").path))
        }
    }

    @Test @MainActor func allStagedClipsReadFromTheOpenedSourceAfterPathReplacement() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory
            .appendingPathComponent("castsnip-aircheck-opened-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let source = directory.appendingPathComponent("show.wav")
        let replacement = directory.appendingPathComponent("replacement.wav")
        try ProductionAudioFixtures.writeWAV(to: source, duration: 3) { _, _ in 0.25 }
        try ProductionAudioFixtures.writeWAV(to: replacement, duration: 3) { _, _ in -0.25 }
        let opened = try AircheckExporter.OpenedSource(source)
        try Data(contentsOf: replacement).write(to: source, options: .atomic)
        let chapters = [Chapter(title: "Intro", startTime: 0, endTime: 500),
                        Chapter(title: "Midroll", startTime: 1_000, endTime: 1_500)]
        let staged = try await opened.stageFolder(chapters: chapters, in: directory.appendingPathComponent("Staging"))
        defer { staged.discard() }

        let clips = try staged.publish(to: directory.appendingPathComponent("Clips"))

        #expect(clips.count == chapters.count)
        for url in clips {
            let clip = try AVAudioFile(forReading: url)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: clip.processingFormat, frameCapacity: 1))
            try clip.read(into: buffer)
            let channels = try #require(buffer.floatChannelData)
            #expect(buffer.frameLength == 1)
            #expect(channels[0][0] == 0.25)
        }
    }

    @MainActor
    private func restartExport(from source: URL, chapters: [Chapter] = [Chapter(title: "Intro", startTime: 0, endTime: 500)],
                               in directory: URL, _ whileExpired: (AircheckExporter.FolderExport) throws -> Void) async throws -> [URL] {
        let work = BackgroundWork()
        let export = try AircheckExporter.FolderExport(from: source, chapters: chapters)
        let (results, completion) = AsyncStream.makeStream(of: Result<[URL], Error>.self)
        export.start(using: work, to: directory.appendingPathComponent("Clips"),
                     in: directory.appendingPathComponent("Staging")) { result in
            completion.yield(result)
            completion.finish()
        }
        let job = try #require(work.running.first)
        work.continuedTaskExpired(job)
        try whileExpired(export)
        try #require(work.resumeInterrupted() == ["Exporting chapter clips"])

        var iterator = results.makeAsyncIterator()
        let result = await iterator.next()
        #expect(!work.isBusy)
        return try #require(result).get()
    }
}

private func encodeTestImage(_ color: PlatformColor) -> PlatformImage {
    TestImage.solid(color, side: 2)
}

enum ProductionAudioFixtures {
    static func writeSineWAV(to url: URL, duration: TimeInterval, sampleRate: Double = 44_100) throws {
        try writeWAV(to: url, duration: duration, sampleRate: sampleRate) { index, rate in
            Float(sin(2 * Double.pi * 440 * Double(index) / rate))
        }
    }

    static func writeWAV(
        to url: URL,
        duration: TimeInterval,
        sampleRate: Double = 44_100,
        sample: (Int, Double) -> Float
    ) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frameCount = AVAudioFrameCount(duration * sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        let channel = buffer.floatChannelData![0]
        for index in 0..<Int(frameCount) {
            channel[index] = sample(index, sampleRate)
        }
        try file.write(from: buffer)
    }
}
