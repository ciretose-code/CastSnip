import Testing
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import AutoEditKit
import UniformTypeIdentifiers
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

    private func square(_ color: PlatformColor) -> PlatformImage {
        TestImage.solid(color, side: 8)
    }

    @MainActor
    private func pickerCenter() -> FilePickerCenter {
        let suite = "ShowDefaultsTests-picker-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return FilePickerCenter(bookmarks: SecurityScopedBookmarkStore(defaults: defaults))
    }

    @MainActor
    @Test func aPickedImageBecomesTheArtwork() throws {
        let (show, _) = isolated()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PickedArtwork-\(UUID().uuidString).png")
        defer {
            show.clearArtwork()
            try? FileManager.default.removeItem(at: url)
        }
        try #require(square(.red).pngRepresentation()).write(to: url)
        try #require(PlatformImage.contentsOf(url) != nil)
        try #require(show.artwork == nil)
        let center = pickerCenter()
        let actions = ShowDefaultsView.ArtworkActions()
        center.present(actions.artworkRequest(for: show))
        try #require(center.isPresenting)
        center.dismissed()
        center.finish(.success([url]))
        #expect(actions.message == nil)
        #expect(show.artwork != nil)
        #expect(FileManager.default.fileExists(atPath: show.artworkURL.path))
    }

    @MainActor
    @Test func anUnusableFileKeepsTheArtworkAndSaysSo() throws {
        let (show, _) = isolated()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("UnusableArtwork-\(UUID().uuidString).png")
        defer {
            show.clearArtwork()
            try? FileManager.default.removeItem(at: url)
        }
        try show.setArtwork(square(.red))
        let artwork = try #require(show.artwork)
        let bytes = try Data(contentsOf: show.artworkURL)
        try Data("not an image".utf8).write(to: url)
        try #require(FileManager.default.fileExists(atPath: url.path))
        try #require(PlatformImage.contentsOf(url) == nil)

        let center = pickerCenter()
        let actions = ShowDefaultsView.ArtworkActions()
        center.present(actions.artworkRequest(for: show))
        center.dismissed()
        center.finish(.success([url]))
        #expect(actions.message == ShowDefaultsStore.unusableArtworkMessage)
        #expect(show.artwork === artwork)
        #expect(try Data(contentsOf: show.artworkURL) == bytes)

        center.present(actions.artworkRequest(for: show))
        try #require(actions.message == nil)
        center.dismissed()
        center.finish(.failure(CocoaError(.fileReadNoPermission)))
        #expect(actions.message == ShowDefaultsStore.unusableArtworkMessage)
        #expect(show.artwork === artwork)
        #expect(try Data(contentsOf: show.artworkURL) == bytes)
        #expect(show.useArtwork(from: nil) == ShowDefaultsStore.unusableArtworkMessage)
        #expect(show.useArtwork(image: nil) == ShowDefaultsStore.unusableArtworkMessage)
        #expect(show.artwork === artwork)
        #expect(try Data(contentsOf: show.artworkURL) == bytes)
    }

    @MainActor
    @Test func pastedImageBecomesTheArtwork() throws {
        let (show, _) = isolated()
        let board = PlatformPasteboard.unique()
        defer {
            show.clearArtwork()
            board.release()
        }
        try #require(show.artwork == nil)
        board.setImageData(try #require(square(.red).pngRepresentation()), type: .png)
        try #require(ArtDrop.imageData(from: board) != nil)
        #expect(show.pasteArtwork(from: board) == nil)
        let artwork = try #require(show.artwork)
        #expect(FileManager.default.fileExists(atPath: show.artworkURL.path))
        board.setString("Text on the clipboard")
        try #require(ArtDrop.imageData(from: board) == nil)
        #expect(show.pasteArtwork(from: board) == ShowDefaultsStore.emptyClipboardMessage)
        #expect(show.artwork === artwork)
    }

    @MainActor
    @Test func aDelayedDropCannotReplacePastedArtworkOrReportAnOldError() throws {
        let (show, _) = isolated()
        let board = PlatformPasteboard.unique()
        let actions = ShowDefaultsView.ArtworkActions()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DroppedArtwork-\(UUID().uuidString).png")
        defer {
            show.clearArtwork()
            board.release()
            try? FileManager.default.removeItem(at: url)
        }
        try #require(square(.red).pngRepresentation()).write(to: url)
        actions.complete(actions.begin(in: show), in: show) { show.useArtwork(from: url) }
        let original = try #require(show.artwork)
        let originalBytes = try Data(contentsOf: show.artworkURL)
        try #require(actions.message == nil)

        let delayedDrop = actions.begin(in: show)
        board.setImageData(try #require(square(.blue).pngRepresentation()), type: .png)
        try #require(ArtDrop.imageData(from: board) != nil)
        actions.paste(in: show, from: board)
        let pasted = try #require(show.artwork)
        let pastedBytes = try Data(contentsOf: show.artworkURL)
        try #require(pasted !== original && pastedBytes != originalBytes && actions.message == nil)

        actions.complete(delayedDrop, in: show) { show.useArtwork(from: url) }
        #expect(show.artwork === pasted)
        #expect(try Data(contentsOf: show.artworkURL) == pastedBytes)
        actions.complete(delayedDrop, in: show) { show.useArtwork(image: nil) }
        #expect(actions.message == nil)

        let anotherDrop = actions.begin(in: show)
        board.setString("Text on the clipboard")
        try #require(ArtDrop.imageData(from: board) == nil)
        actions.paste(in: show, from: board)
        try #require(actions.message == ShowDefaultsStore.emptyClipboardMessage)
        actions.complete(anotherDrop, in: show) { show.useArtwork(image: square(.red)) }
        #expect(show.artwork === pasted)
        #expect(actions.message == ShowDefaultsStore.emptyClipboardMessage)
    }

    @MainActor
    @Test func clearingOrChoosingArtworkInvalidatesADelayedDrop() throws {
        let (show, _) = isolated()
        defer { show.clearArtwork() }
        let actions = ShowDefaultsView.ArtworkActions()
        try show.setArtwork(square(.red))
        try #require(show.artwork != nil)

        let beforeClear = actions.begin(in: show)
        actions.clear(in: show)
        try #require(show.artwork == nil)
        actions.complete(beforeClear, in: show) { show.useArtwork(image: square(.blue)) }
        #expect(show.artwork == nil)

        let beforeChoose = actions.begin(in: show)
        let center = pickerCenter()
        center.present(actions.artworkRequest(for: show))
        try #require(center.isPresenting && actions.message == nil)
        actions.complete(beforeChoose, in: show) { show.useArtwork(image: nil) }
        #expect(actions.message == nil)
    }

    @MainActor
    @Test func aDropFromAnEarlierSettingsViewCannotReplaceNewerArtwork() throws {
        let (show, _) = isolated()
        let board = PlatformPasteboard.unique()
        defer { show.clearArtwork(); board.release() }
        let earlier = ShowDefaultsView.ArtworkActions()
        let later = ShowDefaultsView.ArtworkActions()
        let drop = earlier.begin(in: show)
        try #require(show.artwork == nil)
        board.setImageData(try #require(square(.blue).pngRepresentation()), type: .png)
        try #require(ArtDrop.imageData(from: board) != nil)
        later.paste(in: show, from: board)
        let pasted = try #require(show.artwork)
        let pastedBytes = try Data(contentsOf: show.artworkURL)
        try #require(later.message == nil)

        earlier.complete(drop, in: show) { show.useArtwork(image: square(.red)) }
        #expect(show.artwork === pasted)
        #expect(try Data(contentsOf: show.artworkURL) == pastedBytes)
    }

    #if os(macOS)
    @MainActor
    @Test func cancellingTheOpenPanelKeepsAPendingDrop() throws {
        let (show, _) = isolated()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ChosenArtwork-\(UUID().uuidString).png")
        defer {
            show.clearArtwork()
            try? FileManager.default.removeItem(at: url)
        }
        let actions = ShowDefaultsView.ArtworkActions()
        let drop = actions.begin(in: show)
        try #require(show.artwork == nil)
        actions.choose(in: show) { nil }
        actions.complete(drop, in: show) { show.useArtwork(image: square(.red)) }
        let dropped = try #require(show.artwork)
        let droppedBytes = try Data(contentsOf: show.artworkURL)

        let anotherDrop = actions.begin(in: show)
        try #require(square(.blue).pngRepresentation()).write(to: url)
        try #require(PlatformImage.contentsOf(url) != nil)
        actions.choose(in: show) { url }
        let chosen = try #require(show.artwork)
        let chosenBytes = try Data(contentsOf: show.artworkURL)
        try #require(chosen !== dropped && chosenBytes != droppedBytes && actions.message == nil)
        actions.complete(anotherDrop, in: show) { show.useArtwork(image: square(.red)) }
        #expect(show.artwork === chosen)
        #expect(try Data(contentsOf: show.artworkURL) == chosenBytes)
    }
    #endif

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
        #expect(show.feedURL.isEmpty, "no feed until one is typed: no permalink row")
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
        first.feedURL = "https://example.com/feed.xml"
        let later = ShowDefaultsStore(defaults: defaults, artworkURL: art, buildDefaults: Self.aShow)
        #expect(later.showName == "Typed Show" && later.authors == "Typed Hosts" && later.filePrefix == "typed")
        #expect(later.feedURL == "https://example.com/feed.xml")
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

    @Test func feedURLDraftReachesTheStoreOnlyWhenCommitted() {
        let (show, _) = isolated(.neutral)
        show.feedURL = "https://show.example/feed.xml"
        var draft = ShowDefaultsView.FeedURLDraft()
        #expect(draft.displayedText(in: show) == "https://show.example/feed.xml")

        draft.text = "https://sh"
        #expect(draft.displayedText(in: show) == "https://sh")
        #expect(show.feedURL == "https://show.example/feed.xml", "a half-typed address doesn't reach the Episode tab")

        draft.text = "https://other.example/rss"
        draft.commit(to: show)
        #expect(show.feedURL == "https://other.example/rss")
        #expect(draft.text == nil)
        #expect(draft.displayedText(in: show) == "https://other.example/rss")

        draft.text = ""
        #expect(show.feedURL == "https://other.example/rss")
        draft.commit(to: show)
        #expect(show.feedURL.isEmpty)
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

struct EpisodePermalinkTests {
    private static let feed = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:i="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:podcast="https://podcastindex.org/namespace/1.0" xmlns:p="https://podcastindex.org/namespace/1.0" xmlns:atom="http://www.w3.org/2005/Atom" xmlns:legacy="https://github.com/Podcastindex-org/podcast-namespace/blob/main/docs/1.0.md">
        <channel>
        <title>A Show</title>
        <link>https://show.example/</link>
        <atom:link href="https://show.example/feed.xml" rel="self" type="application/rss+xml"/>
        <image><title>A Show</title><link>https://show.example/</link><url>https://show.example/art.jpg</url></image>
        <item>
          <title>471: Next Week</title>
          <link><![CDATA[https://show.example/episodes/?e=471]]></link>
          <itunes:episode>471</itunes:episode>
        </item>
        <item>
          <title>470.5: Bonus</title>
          <link>https://show.example/episodes/?e=470.5</link>
          <podcast:episode>470.5</podcast:episode>
        </item>
        <item>
          <title>Miniature Thrusters</title>
          <link>https://show.example/episodes/?e=470</link>
          <atom:link href="https://show.example/wrong" rel="alternate"/>
          <i:episode>470</i:episode>
        </item>
        <item>
          <title><![CDATA[469: Title & More]]></title>
          <link>https://show.example/episodes/?e=469&amp;x=1</link>
        </item>
        <item>
          <title>12: Tagged Otherwise</title>
          <link>https://show.example/episodes/?e=468</link>
          <p:episode>468</p:episode>
        </item>
        <item>
          <title>467: No Link Yet</title>
          <image><link>https://show.example/</link></image>
        </item>
        <item>
          <title>99: Older Namespace</title>
          <link>https://show.example/episodes/?e=466</link>
          <legacy:episode>466</legacy:episode>
        </item>
        <item>
          <title>465.5: Untagged Bonus</title>
          <link>https://show.example/episodes/?e=465.5</link>
        </item>
        </channel>
        </rss>
        """

    private var data: Data { Data(Self.feed.utf8) }

    @Test func readsEachItemsTitleLinkAndEpisode() throws {
        let items = try #require(EpisodePermalink.items(inFeed: data))
        try #require(items.count == 8)
        #expect(items[0] == .init(title: "471: Next Week", link: "https://show.example/episodes/?e=471", itunesEpisode: "471"))
        #expect(items[1].podcastEpisode == "470.5")
        #expect(items[2].itunesEpisode == "470")
        #expect(items[2].link == "https://show.example/episodes/?e=470")
        #expect(items[3].title == "469: Title & More" && items[3].link == "https://show.example/episodes/?e=469&x=1")
        #expect(items[6] == .init(title: "99: Older Namespace", link: "https://show.example/episodes/?e=466", podcastEpisode: "466"))
        #expect(items[7] == .init(title: "465.5: Untagged Bonus", link: "https://show.example/episodes/?e=465.5"))
        #expect(!items.contains { $0.link == "https://show.example/" })
    }

    @Test func findsByItunesEpisodeWithAliasedNamespace() {
        let feed = EpisodePermalink.Feed(data: data)
        #expect(feed.status(forEpisode: 470) == .found("https://show.example/episodes/?e=470"))
        let tagged = EpisodePermalink.FeedItem(title: "12: Tagged Otherwise", itunesEpisode: "470", podcastEpisode: "468")
        #expect(tagged.number == 470)
    }

    @Test func fractionalPodcastEpisodeDoesNotMatchAWholeEpisode() {
        let bonus = EpisodePermalink.FeedItem(title: "470.5: Bonus", link: "https://show.example/episodes/?e=470.5",
                                              itunesEpisode: "unknown", podcastEpisode: "470.5")
        let feed = EpisodePermalink.Feed.loaded([bonus])
        #expect(feed.status(forEpisode: 470) == .notInFeed(470))
        let whole = EpisodePermalink.FeedItem(title: "Bonus", podcastEpisode: "470.0")
        #expect(whole.number == 470)
    }

    @Test func fractionalTitleDoesNotMatchAWholeEpisode() {
        let feed = EpisodePermalink.Feed(data: data)
        #expect(feed.status(forEpisode: 465) == .notInFeed(465))
        #expect(EpisodePermalink.FeedItem(title: "470.5: Bonus", link: "https://show.example/episodes/?e=470.5").number == nil)
        #expect(EpisodePermalink.FeedItem(title: "470.0: Rerun").number == 470)
        let tagged = EpisodePermalink.FeedItem(title: "470: Bonus", podcastEpisode: "470.5")
        #expect(tagged.number == nil, "a fractional tag still decides over the title")
    }

    @Test func findsByTitlePrefixOnly() {
        let feed = EpisodePermalink.Feed(data: data)
        #expect(feed.status(forEpisode: 469) == .found("https://show.example/episodes/?e=469&x=1"))
        let tagged = EpisodePermalink.FeedItem(title: "469: Title & More", itunesEpisode: "unknown", podcastEpisode: "470oops")
        #expect(tagged.number == 469)
    }

    @Test func linkInCDATA() {
        let feed = EpisodePermalink.Feed(data: data)
        #expect(feed.status(forEpisode: 471) == .found("https://show.example/episodes/?e=471"))
    }

    @Test func podcastEpisodeTagWithAliasedNamespaceBeatsTheTitle() {
        let feed = EpisodePermalink.Feed(data: data)
        #expect(feed.status(forEpisode: 468) == .found("https://show.example/episodes/?e=468"))
        #expect(feed.status(forEpisode: 12) == .notInFeed(12))
    }

    @Test func podcastEpisodeTagInTheOlderNamespace() {
        let feed = EpisodePermalink.Feed(data: data)
        #expect(feed.status(forEpisode: 466) == .found("https://show.example/episodes/?e=466"))
        #expect(feed.status(forEpisode: 99) == .notInFeed(99), "the tag beats the title")
    }

    @Test func absentEpisodeIsNotInFeed() {
        let feed = EpisodePermalink.Feed(data: data)
        #expect(feed.status(forEpisode: 472) == .notInFeed(472))
        #expect(EpisodePermalink.Status.notInFeed(472).message == "Episode 472 isn't in the feed yet.")
    }

    @Test func episodeWithNoDirectLinkHasNoPermalink() {
        let feed = EpisodePermalink.Feed(data: data)
        let status = feed.status(forEpisode: 467)
        #expect(status == .missingPermalink(467))
        #expect(status.message == "Episode 467 has no permalink in the feed.")
    }

    @Test func firstMatchingItemWithALinkWins() {
        let feed = EpisodePermalink.Feed.loaded([
            .init(title: "467: No Link Yet"),
            .init(title: "467: Linked", link: "https://show.example/episodes/?e=467"),
            .init(title: "467: Duplicate", link: "https://show.example/duplicate"),
        ])
        #expect(feed.status(forEpisode: 467) == .found("https://show.example/episodes/?e=467"))
    }

    @Test func notAFeed() {
        let malformed = Data("<html><body>".utf8)
        #expect(EpisodePermalink.items(inFeed: malformed) == nil)
        #expect(EpisodePermalink.Feed(data: malformed).status(forEpisode: 470) == .failed(EpisodePermalink.noEpisodesMessage))
        let page = Data("<html><body><p>Hello</p></body></html>".utf8)
        #expect(EpisodePermalink.items(inFeed: page) == nil)
        #expect(EpisodePermalink.Feed(data: page).status(forEpisode: 470) == .failed(EpisodePermalink.noEpisodesMessage))
    }

    @Test(arguments: [
        #"<tv><channel id="station"><display-name>Station</display-name></channel></tv>"#,
        #"<rss version="2.0"><wrapper><channel/></wrapper></rss>"#,
        #"<other:rss xmlns:other="urn:other"><channel/></other:rss>"#,
        #"<rss xmlns:other="urn:other"><other:channel/></rss>"#,
    ])
    func rejectsXMLWithoutAnRSSChannel(xml: String) {
        let data = Data(xml.utf8)
        #expect(EpisodePermalink.items(inFeed: data) == nil)
        #expect(EpisodePermalink.Feed(data: data).status(forEpisode: 470) == .failed(EpisodePermalink.noEpisodesMessage))
    }

    @Test func feedWithNoItemsIsLoadedAndEmpty() throws {
        let empty = Data("<rss version=\"2.0\"><channel><title>A Show</title></channel></rss>".utf8)
        let items = try #require(EpisodePermalink.items(inFeed: empty))
        #expect(items.isEmpty)
        let status = EpisodePermalink.Feed(data: empty).status(forEpisode: 470)
        #expect(status == .notInFeed(470))
        #expect(status.message == "Episode 470 isn't in the feed yet.")
    }

    @Test func episodeNumberFromTitleThenFileName() {
        func file(_ path: String) -> URL { URL(fileURLWithPath: path) }

        #expect(EpisodePermalink.episodeNumber(title: "470: Miniature Thrusters", fileURL: file("/x/other_999.wav"), filePrefix: "") == 470)
        #expect(EpisodePermalink.episodeNumber(title: "470.5: Bonus", fileURL: file("/x/mostlysecurity470.mp3"), filePrefix: "mostlysecurity") == nil,
                "a fractional title names no whole episode, so the file name isn't used")
        #expect(EpisodePermalink.episodeNumber(title: "468", fileURL: nil, filePrefix: "") == 468)
        #expect(EpisodePermalink.episodeNumber(title: "", fileURL: file("/x/host_episode_470-mix.wav"), filePrefix: "") == 470)
        #expect(EpisodePermalink.episodeNumber(title: "Miniature Thrusters", fileURL: file("/x/mostlysecurity470.mp3"), filePrefix: "") == 470)
        #expect(EpisodePermalink.episodeNumber(title: "", fileURL: file("/x/mostlysecurity470.mp3"), filePrefix: " MostlySecurity ") == 470)
        #expect(EpisodePermalink.episodeNumber(title: "", fileURL: file("/x/mostlysecurity470-edit2.mp3"), filePrefix: "mostlysecurity") == 470)
        #expect(EpisodePermalink.episodeNumber(title: "", fileURL: file("/x/mostlysecurity-470-edit2.mp3"), filePrefix: "mostlysecurity") == 470)
        #expect(EpisodePermalink.episodeNumber(title: "", fileURL: file("/x/mostlysecurity_470-edit2.mp3"), filePrefix: "mostlysecurity") == 470)
        #expect(EpisodePermalink.episodeNumber(title: "", fileURL: file("/x/mostlysecurity470-edit2.mp3"), filePrefix: "") == 2)
        #expect(EpisodePermalink.episodeNumber(title: "Episode Notes", fileURL: file("/x/episode.wav"), filePrefix: "") == nil)
        #expect(EpisodePermalink.episodeNumber(title: "", fileURL: nil, filePrefix: "x") == nil)
    }

    @Test func leadingNumber() {
        #expect(EpisodePermalink.leadingNumber("470: Miniature Thrusters") == 470)
        #expect(EpisodePermalink.leadingNumber("470.5: Bonus") == nil)
        #expect(EpisodePermalink.leadingNumber("470.0: Rerun") == 470)
        #expect(EpisodePermalink.leadingNumber("470. Miniature Thrusters") == 470)
        #expect(EpisodePermalink.leadingNumber("  470 - x") == 470)
        #expect(EpisodePermalink.leadingNumber("4700: x") == 4700)
        #expect(EpisodePermalink.leadingNumber("Episode 470") == nil)
        #expect(EpisodePermalink.leadingNumber("#470") == nil)
        #expect(EpisodePermalink.leadingNumber("") == nil)
    }

    @Test func feedURLMustBeAWebAddress() {
        #expect(EpisodePermalink.feedURL(from: "  https://show.example/feed.xml ")?.absoluteString == "https://show.example/feed.xml")
        #expect(EpisodePermalink.feedURL(from: "http://show.example/rss") != nil)
        #expect(EpisodePermalink.feedURL(from: "") == nil)
        #expect(EpisodePermalink.feedURL(from: "show.example/feed.xml") == nil)
        #expect(EpisodePermalink.feedURL(from: "file:///tmp/feed.xml") == nil)
        #expect(EpisodePermalink.feedURL(from: "https://") == nil)
    }

    @Test func oneFeedFetchSupportsMultipleEpisodeLookups() async throws {
        let directory = FileManager.default.temporaryDirectory
        let file = directory.appendingPathComponent("feed-\(UUID().uuidString).xml")
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)
        let feed = await EpisodePermalink.fetch(from: file)
        #expect(feed.status(forEpisode: 4) == .notInFeed(4))
        #expect(feed.status(forEpisode: 47) == .notInFeed(47))
        #expect(feed.status(forEpisode: 470) == .found("https://show.example/episodes/?e=470"))

        let missingFile = directory.appendingPathComponent("feed-\(UUID().uuidString).xml")
        if case .failed = await EpisodePermalink.fetch(from: missingFile) {} else {
            Issue.record("a missing feed is a failure")
        }
    }

    @MainActor
    @Test func copyPutsTheLinkOnThePasteboard() {
        let board = PlatformPasteboard.unique()
        defer { board.release() }
        EpisodePermalink.copy("https://show.example/episodes/?e=470", to: board)
        #expect(board.string == "https://show.example/episodes/?e=470")
    }
}
