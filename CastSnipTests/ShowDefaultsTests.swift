import Testing
import AppKit
import Foundation
import AutoEditKit
@testable import CastSnip

struct ShowDefaultsTests {
    /// A show's values, as a Debug build gets them from Configs/Local.xcconfig. The tests pass
    /// them in, so they do not depend on what this machine's build was configured with.
    private static let aShow = ShowBuildDefaults(showName: "Mostly Security", authors: "Eric Wuehler and Jon King",
                                                 filePrefix: "mostlysecurity")

    private func isolated(_ build: ShowBuildDefaults = aShow) -> (ShowDefaultsStore, ShowAutofillStore) {
        let suite = "CastSnip.ShowDefaultsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let art = FileManager.default.temporaryDirectory.appendingPathComponent("ShowArtwork-\(UUID().uuidString).jpg")
        return (ShowDefaultsStore(defaults: defaults, artworkURL: art, buildDefaults: build), ShowAutofillStore(defaults: defaults))
    }

    private func square(_ color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: 8, height: 8))
        image.lockFocus(); color.setFill(); NSRect(x: 0, y: 0, width: 8, height: 8).fill(); image.unlockFocus()
        return image
    }

    @Test func showArtworkFillsEmptyShowFilesOnly() throws {
        let (show, autofill) = isolated()
        defer { show.clearArtwork() }
        #expect(show.artwork == nil)
        try show.setArtwork(square(.red))
        #expect(show.artwork != nil)
        #expect(FileManager.default.fileExists(atPath: show.artworkURL.path))
        // reloads from the stored file
        let reloaded = ShowDefaultsStore(defaults: UserDefaults(suiteName: "x-\(UUID().uuidString)")!, artworkURL: show.artworkURL)
        #expect(reloaded.artwork != nil)

        let empty = Podcast()
        autofill.applyToPodcastIfEmpty(empty, filename: "/x/mostlysecurity468.wav", show: show)
        #expect(empty.logo != nil)

        let existing = square(.blue)
        let hasArt = Podcast(); hasArt.logo = existing
        autofill.applyToPodcastIfEmpty(hasArt, filename: "/x/mostlysecurity468.mp3", show: show)
        #expect(hasArt.logo === existing)

        let other = Podcast()
        autofill.applyToPodcastIfEmpty(other, filename: "/x/someothershow12.mp3", show: show)
        #expect(other.logo == nil)

        show.clearArtwork()
        #expect(show.artwork == nil)
        let cleared = Podcast()
        autofill.applyToPodcastIfEmpty(cleared, filename: "/x/mostlysecurity468.wav", show: show)
        #expect(cleared.logo == nil)
    }

    @Test func aBuildConfiguredForAShowStartsWithItsValues() {
        let (show, _) = isolated()
        #expect(show.showName == "Mostly Security")
        #expect(show.authors == "Eric Wuehler and Jon King")
        #expect(show.filePrefix == "mostlysecurity")
        #expect(show.encodeFormat == EncodeFormat(bitrate: .kbps96, channels: .mono, sampleRate: .hz44100))
    }

    @Test func committedDefaultsNameNoShow() {
        #expect(ShowBuildDefaults.neutral == ShowBuildDefaults(showName: "My Podcast", authors: "", filePrefix: ""))
        let (show, _) = isolated(.neutral)
        #expect(show.showName == "My Podcast")
        #expect(show.authors.isEmpty)
        #expect(show.filePrefix.isEmpty)
        // the encode format is not a show value: it stays 96 kbps mono 44.1 kHz
        #expect(show.encodeFormat == EncodeFormat(bitrate: .kbps96, channels: .mono, sampleRate: .hz44100))
    }

    @Test func neutralDefaultsClaimNoFile() {
        let (show, autofill) = isolated(.neutral)
        #expect(!show.isShowFile("mostlysecurity468.mp3"))
        #expect(!show.isShowFile("mypodcast12.mp3"))
        let podcast = Podcast()
        autofill.applyToPodcastIfEmpty(podcast, filename: "/x/mostlysecurity468.wav", show: show)
        #expect(podcast.title.isEmpty && podcast.artist.isEmpty, "no placeholder is written into a file")
        #expect(podcast.episode == "468")
        let tracks = [URL(fileURLWithPath: "/x/468/host_a_468.mp3"), URL(fileURLWithPath: "/x/468/host_b_468.mp3")]
        #expect(show.mixName(forTracks: tracks) == "host_a_468-mix")
    }

    @Test func buildDefaultsComeFromTheInfoPlist() {
        let info: [String: Any] = [ShowBuildDefaults.showNameInfoKey: "A Show", ShowBuildDefaults.authorsInfoKey: " Ann and Bo ",
                                   ShowBuildDefaults.filePrefixInfoKey: "ashow"]
        #expect(ShowBuildDefaults.fromInfo(info) == ShowBuildDefaults(showName: "A Show", authors: "Ann and Bo", filePrefix: "ashow"))
        // not configured (no Local.xcconfig, or a Release build): the keys are present but empty
        let unset: [String: Any] = [ShowBuildDefaults.showNameInfoKey: "", ShowBuildDefaults.authorsInfoKey: "  ",
                                    ShowBuildDefaults.filePrefixInfoKey: ""]
        #expect(ShowBuildDefaults.fromInfo(unset) == .neutral)
        #expect(ShowBuildDefaults.fromInfo(nil) == .neutral)
        #expect(ShowBuildDefaults.fromInfo([ShowBuildDefaults.filePrefixInfoKey: 7]) == .neutral)
    }

    @Test func theAppsInfoPlistCarriesTheShowKeys() {
        // The tests are hosted in the app. The keys must exist (possibly empty), or a show
        // configured in Configs/Local.xcconfig would be silently ignored.
        for key in [ShowBuildDefaults.showNameInfoKey, ShowBuildDefaults.authorsInfoKey, ShowBuildDefaults.filePrefixInfoKey] {
            #expect(Bundle.main.object(forInfoDictionaryKey: key) is String, "\(key) is missing from Info.plist")
        }
    }

    @Test func savedValuesWinOverBuildDefaults() {
        let suite = "CastSnip.ShowDefaultsTests.saved.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let art = FileManager.default.temporaryDirectory.appendingPathComponent("ShowArtwork-\(UUID().uuidString).jpg")
        let first = ShowDefaultsStore(defaults: defaults, artworkURL: art, buildDefaults: .neutral)
        first.showName = "Typed Show"; first.authors = "Typed Hosts"; first.filePrefix = "typed"
        let later = ShowDefaultsStore(defaults: defaults, artworkURL: art, buildDefaults: Self.aShow)
        #expect(later.showName == "Typed Show" && later.authors == "Typed Hosts" && later.filePrefix == "typed")
    }

    @Test func showEncodeFormatPersistsAndWinsForShowFiles() {
        let suite = "CastSnip.ShowDefaultsTests.encode.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let art = FileManager.default.temporaryDirectory.appendingPathComponent("ShowArtwork-\(UUID().uuidString).jpg")
        let show = ShowDefaultsStore(defaults: defaults, artworkURL: art, buildDefaults: Self.aShow)
        show.encodeFormat.bitrate = .kbps128
        let again = ShowDefaultsStore(defaults: defaults, artworkURL: art, buildDefaults: Self.aShow)
        #expect(again.encodeFormat == EncodeFormat(bitrate: .kbps128, channels: .mono, sampleRate: .hz44100))

        let last = EncodeBitrateStore(defaults: defaults)   // never chose channels: follows the source
        #expect(last.initialFormat(sourceChannels: 1, showFormat: nil).channels == .mono)
        #expect(last.initialFormat(sourceChannels: 2, showFormat: nil).channels == .stereo)
        #expect(last.initialFormat(sourceChannels: 2, showFormat: again.encodeFormat) == again.encodeFormat)
        last.apply(EncodeFormat(bitrate: .kbps64, channels: .stereo, sampleRate: .hz48000))
        let reloaded = EncodeBitrateStore(defaults: defaults)
        #expect(reloaded.initialFormat(sourceChannels: 1, showFormat: nil)
                == EncodeFormat(bitrate: .kbps64, channels: .stereo, sampleRate: .hz48000))
    }

    @Test func episodeNumberAndMixNameFromTracks() {
        let (show, _) = isolated()
        let tracks = [URL(fileURLWithPath: "/x/468/jon_episode_468.mp3"), URL(fileURLWithPath: "/x/468/mostly_eric_468.mp3")]
        #expect(ShowDefaultsStore.episodeNumber(fromTracks: tracks) == "468")
        #expect(show.mixName(forTracks: tracks) == "mostlysecurity468")
        let mismatched = [URL(fileURLWithPath: "/x/a_467.wav"), URL(fileURLWithPath: "/x/b_468.wav")]
        #expect(ShowDefaultsStore.episodeNumber(fromTracks: mismatched) == nil)
        #expect(show.mixName(forTracks: mismatched) == "a_467-mix")
        show.filePrefix = "  "
        #expect(show.mixName(forTracks: tracks) == "jon_episode_468-mix")
    }

    @Test func showFilesGetShowAuthorsAndEpisode() {
        let (show, autofill) = isolated()
        let podcast = Podcast()
        autofill.applyToPodcastIfEmpty(podcast, filename: "/x/mostlysecurity468.wav", show: show)
        #expect(podcast.title == "Mostly Security")
        #expect(podcast.artist == "Eric Wuehler and Jon King")
        #expect(podcast.episode == "468")
        // typed values stay; other shows' files get no show defaults
        let typed = Podcast(); typed.artist = "Someone"
        autofill.applyToPodcastIfEmpty(typed, filename: "/x/mostlysecurity468.mp3", show: show)
        #expect(typed.artist == "Someone")
        let other = Podcast()
        autofill.applyToPodcastIfEmpty(other, filename: "/x/atp100.mp3", show: show)
        #expect(other.title.isEmpty && other.artist.isEmpty && other.episode == "100")
    }

    @Test func neverDefaultsToAnExistingFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("show-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(MixCache.freeName("mostlysecurity468.mp3", in: dir) == "mostlysecurity468.mp3")
        try Data().write(to: dir.appendingPathComponent("mostlysecurity468.mp3"))
        #expect(MixCache.freeName("mostlysecurity468.mp3", in: dir) == "mostlysecurity468-edit.mp3")
        try Data().write(to: dir.appendingPathComponent("mostlysecurity468-edit.mp3"))
        #expect(MixCache.freeName("mostlysecurity468.mp3", in: dir) == "mostlysecurity468-edit2.mp3")
    }
}

struct NoFakeMP3Tests {
    @Test func savingAWavUnderAnMP3NameIsRefused() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fake-mp3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = dir.appendingPathComponent("mostlysecurity468.wav")
        try AutoEditSession.writeWAV([Float](repeating: 0, count: 8000), rate: 8000, to: wav)
        let file = AudioFile()
        await file.loadPodcast(from: wav)
        let dest = dir.appendingPathComponent("mostlysecurity468.mp3")
        #expect(throws: AudioFileSaveError.self) { try file.save(to: dest) }
        #expect(!FileManager.default.fileExists(atPath: dest.path))
    }
}
