//
//  ShowDefaultsStore.swift
//  CastSnip
//
//  Settings → Show: defaults for episode metadata and mix names, and the RSS feed
//  address used to find published episodes.
//
//  Nothing about a particular show is committed. Until values are saved in
//  Settings → Show, the store starts from `ShowBuildDefaults`: a placeholder name,
//  no authors and no file prefix, so no file counts as "this show's" by accident.
//  A Debug build can start from your own show's values instead; see
//  Configs/Local.xcconfig.example. Release builds never do.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
import Observation

/// The show values a build starts with, before anything is saved in Settings → Show.
struct ShowBuildDefaults: Equatable {
    var showName: String
    var authors: String
    var filePrefix: String

    static let showNameInfoKey = "CastSnipShowName"
    static let authorsInfoKey = "CastSnipShowAuthors"
    static let filePrefixInfoKey = "CastSnipShowFilePrefix"

    /// The committed defaults. With no file prefix, no file is recognised as this show's.
    static let neutral = ShowBuildDefaults(showName: "My Podcast", authors: "", filePrefix: "")

    /// This build's values: the app's Info.plist, which takes them from the build settings
    /// CASTSNIP_SHOW_NAME, CASTSNIP_SHOW_AUTHORS and CASTSNIP_SHOW_FILE_PREFIX.
    static let current = fromInfo(Bundle.main.infoDictionary)

    /// Each value from `info` when it is a non-blank string, else the neutral one.
    static func fromInfo(_ info: [String: Any]?) -> ShowBuildDefaults {
        func value(_ key: String, _ fallback: String) -> String {
            let text = (info?[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? fallback : text
        }
        return ShowBuildDefaults(showName: value(showNameInfoKey, neutral.showName),
                                 authors: value(authorsInfoKey, neutral.authors),
                                 filePrefix: value(filePrefixInfoKey, neutral.filePrefix))
    }
}

@Observable
final class ShowDefaultsStore {
    static let shared = ShowDefaultsStore()
    static let showNameKey = "showDefaultsShowName"
    static let authorsKey = "showDefaultsAuthors"
    static let prefixKey = "showDefaultsFilePrefix"
    static let encodeBitrateKey = "showDefaultsEncodeBitrate"
    static let encodeChannelsKey = "showDefaultsEncodeChannels"
    static let encodeSampleRateKey = "showDefaultsEncodeSampleRate"
    static let feedURLKey = "showDefaultsFeedURL"

    private let defaults: UserDefaults

    /// Album (TALB): the show.
    var showName: String { didSet { defaults.set(showName, forKey: Self.showNameKey) } }
    /// Artist (TPE1): the hosts.
    var authors: String { didSet { defaults.set(authors, forKey: Self.authorsKey) } }
    /// File name prefix: the mix of episode 468 is `<prefix>468`.
    var filePrefix: String { didSet { defaults.set(filePrefix, forKey: Self.prefixKey) } }
    /// The show's RSS feed. The Episode tab shows a permalink row when set.
    var feedURL: String { didSet { defaults.set(feedURL, forKey: Self.feedURLKey) } }

    /// Encode to MP3 format for this show's episodes (default: the published 96 kbps mono 44.1 kHz).
    var encodeFormat: EncodeFormat {
        didSet {
            defaults.set(encodeFormat.bitrate.rawValue, forKey: Self.encodeBitrateKey)
            defaults.set(encodeFormat.channels.rawValue, forKey: Self.encodeChannelsKey)
            defaults.set(encodeFormat.sampleRate.rawValue, forKey: Self.encodeSampleRateKey)
        }
    }

    /// Episode artwork (APIC "Cover (front)") for this show's episodes that have none.
    /// A copy of the chosen image lives in Application Support (no bookmark needed).
    let artworkURL: URL
    private(set) var artwork: PlatformImage?
    /// The latest artwork action from any Settings view. An earlier one that finishes later is ignored.
    @ObservationIgnored var artworkOperation = UUID()

    static var defaultArtworkURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AutoEdit/ShowArtwork.jpg")
    }

    init(defaults: UserDefaults = .standard, artworkURL: URL = ShowDefaultsStore.defaultArtworkURL,
         buildDefaults: ShowBuildDefaults = .current) {
        self.defaults = defaults
        self.artworkURL = artworkURL
        showName = defaults.string(forKey: Self.showNameKey) ?? buildDefaults.showName
        authors = defaults.string(forKey: Self.authorsKey) ?? buildDefaults.authors
        filePrefix = defaults.string(forKey: Self.prefixKey) ?? buildDefaults.filePrefix
        feedURL = defaults.string(forKey: Self.feedURLKey) ?? ""
        let d = EncodeFormat.showDefault
        encodeFormat = EncodeFormat(
            bitrate: defaults.object(forKey: Self.encodeBitrateKey) == nil ? d.bitrate
                : EncodeBitrate.resolved(defaults.integer(forKey: Self.encodeBitrateKey)),
            channels: EncodeChannels.resolved(defaults.string(forKey: Self.encodeChannelsKey)) ?? d.channels,
            sampleRate: defaults.object(forKey: Self.encodeSampleRateKey) == nil ? d.sampleRate
                : EncodeSampleRate.resolved(defaults.integer(forKey: Self.encodeSampleRateKey)))
        artwork = PlatformImage.contentsOf(artworkURL)
    }

    /// Copies the image file in as the show artwork.
    func setArtwork(from url: URL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let image = PlatformImage.contentsOf(url) else { throw CocoaError(.fileReadCorruptFile) }
        try setArtwork(image)
    }

    /// Stores `image` as the show artwork (JPEG).
    func setArtwork(_ image: PlatformImage) throws {
        guard let jpeg = image.jpegRepresentation(compression: 0.9) else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: artworkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try jpeg.write(to: artworkURL, options: .atomic)
        artwork = PlatformImage(data: jpeg)
    }

    static let unusableArtworkMessage = "That image couldn’t be used. Try another one."
    static let emptyClipboardMessage = "The clipboard has no image to use."

    /// Stores a chosen or dropped image file. Returns the message to show when it can't be used;
    /// the previous artwork then stays.
    func useArtwork(from url: URL?) -> String? {
        guard let url, (try? setArtwork(from: url)) != nil else { return Self.unusableArtworkMessage }
        return nil
    }

    /// The same for an image that is already loaded.
    func useArtwork(image: PlatformImage?) -> String? {
        guard let image, (try? setArtwork(image)) != nil else { return Self.unusableArtworkMessage }
        return nil
    }

    /// The same for the clipboard's image.
    @MainActor
    func pasteArtwork(from pasteboard: PlatformPasteboard = .general) -> String? {
        guard let data = ArtDrop.imageData(from: pasteboard) else { return Self.emptyClipboardMessage }
        return useArtwork(image: PlatformImage(data: data))
    }

    func clearArtwork() {
        try? FileManager.default.removeItem(at: artworkURL)
        artwork = nil
    }

    var trimmedPrefix: String { filePrefix.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The episode number shared by the original tracks' file names (e.g. `jon_episode_468`
    /// and `mostly_eric_468` → "468"); nil when they disagree or have none.
    static func episodeNumber(fromTracks urls: [URL]) -> String? {
        let numbers = urls.map { url -> String? in
            let name = url.deletingPathExtension().lastPathComponent
            return name.matches(of: /\d+/).last.map { String($0.output) }
        }
        guard let first = numbers.first ?? nil, numbers.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    /// The mix's file name (no extension): `<prefix><episode>`, else the first track's name + "-mix".
    func mixName(forTracks urls: [URL]) -> String {
        if !trimmedPrefix.isEmpty, let n = Self.episodeNumber(fromTracks: urls) { return trimmedPrefix + n }
        return (urls.first?.deletingPathExtension().lastPathComponent ?? "episode") + "-mix"
    }

    /// Whether a file name belongs to this show (`<prefix><digits>`), so its defaults apply.
    func isShowFile(_ filename: String) -> Bool {
        guard let parsed = ShowAutofillStore.parse(filename), !trimmedPrefix.isEmpty else { return false }
        return parsed.prefix == trimmedPrefix.lowercased()
    }
}

/// Mixes from the multitrack editor are a large 32-bit working file (about 350 MB for a
/// 30-minute episode): they go in Application Support/AutoEdit/Mixes, not the episode
/// folder, and Encode to MP3 then offers the episode folder for the MP3.
enum MixCache {
    static let foldersKey = "mixCacheEpisodeFolders"
    static let keepDays = 14.0

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AutoEdit/Mixes", isDirectory: true)
    }

    /// Where to write the mix `name`.wav (the folder is created; old mixes are pruned).
    static func url(forName name: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        prune()
        return directory.appendingPathComponent(name).appendingPathExtension("wav")
    }

    static func remember(mix: URL, episodeFolder: URL, defaults: UserDefaults = .standard) {
        var map = defaults.dictionary(forKey: foldersKey) as? [String: String] ?? [:]
        map[mix.standardizedFileURL.path] = episodeFolder.standardizedFileURL.path
        defaults.set(map, forKey: foldersKey)
    }

    /// The episode folder (the original tracks' folder) for a mix made here.
    static func episodeFolder(for mix: URL, defaults: UserDefaults = .standard) -> URL? {
        let map = defaults.dictionary(forKey: foldersKey) as? [String: String] ?? [:]
        return map[mix.standardizedFileURL.path].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// `name` if no such file is in `folder`, else `name-edit`, `name-edit2`, … (extension kept).
    static func freeName(_ name: String, in folder: URL, fileManager fm: FileManager = .default) -> String {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        func file(_ b: String) -> String { ext.isEmpty ? b : b + "." + ext }
        if !fm.fileExists(atPath: folder.appendingPathComponent(name).path) { return name }
        var i = 1
        while true {
            let candidate = file(base + (i == 1 ? "-edit" : "-edit\(i)"))
            if !fm.fileExists(atPath: folder.appendingPathComponent(candidate).path) { return candidate }
            i += 1
        }
    }

    /// Delete mixes not touched for `keepDays`.
    static func prune(now: Date = Date()) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for f in files where f.pathExtension.lowercased() == "wav" || f.lastPathComponent.hasSuffix(".chapters.json")
            || f.lastPathComponent.hasSuffix(".transcript.json") {
            let date = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(date) > keepDays * 86_400 { try? fm.removeItem(at: f) }
        }
    }
}

/// Finds the permalink for a published episode in the show's RSS feed by episode number.
enum EpisodePermalink {
    struct FeedItem: Equatable {
        var title = ""
        var link = ""
        var itunesEpisode: String?
        var podcastEpisode: String?

        /// The whole episode number, using the title only when neither tag supplies a number.
        var number: Int? {
            if let itunesEpisode, let number = Int(itunesEpisode) { return number }
            if let podcastEpisode, let token = EpisodePermalink.numberToken(podcastEpisode, atStart: false) {
                return token.wholeNumber
            }
            return EpisodePermalink.leadingNumber(title)
        }
    }

    enum Feed {
        case loaded([FeedItem])
        case failed(String)

        init(data: Data) {
            if let items = EpisodePermalink.items(inFeed: data) {
                self = .loaded(items)
            } else {
                self = .failed(EpisodePermalink.noEpisodesMessage)
            }
        }

        func status(forEpisode number: Int) -> Status {
            switch self {
            case .loaded(let items):
                var hasMatch = false
                for item in items where item.number == number {
                    if !item.link.isEmpty { return .found(item.link) }
                    hasMatch = true
                }
                return hasMatch ? .missingPermalink(number) : .notInFeed(number)
            case .failed(let message):
                return .failed(message)
            }
        }
    }

    enum Status: Equatable {
        case checking
        case found(String)
        case notInFeed(Int)
        case missingPermalink(Int)
        case noNumber
        case failed(String)

        var message: String? {
            switch self {
            case .checking, .found: nil
            case .noNumber: "No episode number in the episode title or the file name."
            case .notInFeed(let number): "Episode \(number) isn't in the feed yet."
            case .missingPermalink(let number): "Episode \(number) has no permalink in the feed."
            case .failed(let message): message
            }
        }
    }

    static let badFeedURLMessage = "The feed URL in Settings → Show isn't a web address (https://…)."
    static let noEpisodesMessage = "No episodes were found at the feed URL."

    static func feedURL(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
        return url
    }

    /// A number such as "470", "470.0", "+470" or "470.5".
    private struct NumberToken {
        /// Nil when the fractional part is nonzero or the whole number is out of range.
        var wholeNumber: Int?
    }

    /// Reads a number from the whole of `text`, or with `atStart` from its start after any
    /// spaces. Nil when there is none there.
    private static func numberToken(_ text: String, atStart: Bool) -> NumberToken? {
        let pattern = /\s*(?:([+-]?[0-9]+)(?:\.([0-9]*))?|[+-]?\.([0-9]+))/
        guard let match = atStart ? text.prefixMatch(of: pattern) : text.wholeMatch(of: pattern) else { return nil }
        // A nonzero fractional part rules out a match with any whole episode.
        let fraction = match.2 ?? match.3
        guard fraction?.contains(where: { $0 != "0" }) != true else { return NumberToken(wholeNumber: nil) }
        return NumberToken(wholeNumber: Int(match.1 ?? "0"))
    }

    /// The whole number a title starts with ("470: …"), or nil for a nonzero fractional
    /// part ("470.5: …") or a title without a leading number.
    static func leadingNumber(_ text: String) -> Int? {
        numberToken(text, atStart: true)?.wholeNumber
    }

    /// Uses the title first, then the digits after the show's file prefix, then the last run of digits.
    /// A title that starts with a number decides, even one that names no whole episode ("470.5: …").
    static func episodeNumber(title: String, fileURL: URL?, filePrefix: String) -> Int? {
        if let token = numberToken(title, atStart: true) { return token.wholeNumber }
        guard let fileURL else { return nil }
        let name = fileURL.deletingPathExtension().lastPathComponent.lowercased()
        let prefix = filePrefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !prefix.isEmpty, name.hasPrefix(prefix),
           let match = name.dropFirst(prefix.count).prefixMatch(of: /[-_]?(\d+)/), let number = Int(match.1) {
            return number
        }
        return ShowDefaultsStore.episodeNumber(fromTracks: [fileURL]).flatMap { Int($0) }
    }

    /// The items of an RSS 2.0 feed, possibly none. The feed has an unnamespaced
    /// `<channel>` directly under an unnamespaced `<rss>` root.
    static func items(inFeed data: Data) -> [FeedItem]? {
        let reader = FeedItemReader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.shouldProcessNamespaces = true
        return parser.parse() && reader.sawChannel ? reader.items : nil
    }

    /// Reloads the feed and parses the response off the main actor.
    static func fetch(from url: URL, session: URLSession = .shared) async -> Feed {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        let data: Data
        do {
            let (responseData, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return .failed("Couldn't read the feed (HTTP \(http.statusCode)).")
            }
            data = responseData
        } catch {
            return .failed("Couldn't read the feed: \(error.localizedDescription)")
        }
        return await Task.detached(priority: .utility) { Feed(data: data) }.value
    }

    static func copy(_ link: String, to pasteboard: PlatformPasteboard = .general) {
        pasteboard.setString(link)
    }
}

/// Reads the direct children of each RSS item, including any CDATA text.
private final class FeedItemReader: NSObject, XMLParserDelegate {
    private(set) var items: [EpisodePermalink.FeedItem] = []
    /// Whether the RSS root had a direct `<channel>` child.
    private(set) var sawChannel = false
    private var hasRSSRoot = false
    private var item: EpisodePermalink.FeedItem?
    private var depth = 0
    private var itemDepth = 0
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        depth += 1
        text = ""
        let isUnnamespaced = (namespaceURI ?? "").isEmpty
        if depth == 1 {
            hasRSSRoot = elementName == "rss" && isUnnamespaced
        } else if depth == 2, hasRSSRoot, elementName == "channel", isUnnamespaced {
            sawChannel = true
        }
        if item == nil, elementName == "item", isUnnamespaced {
            item = EpisodePermalink.FeedItem()
            itemDepth = depth
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { text += String(decoding: CDATABlock, as: UTF8.self) }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        defer {
            depth -= 1
            text = ""
        }
        guard let item else { return }
        if depth == itemDepth {
            items.append(item)
            self.item = nil
            return
        }
        guard depth == itemDepth + 1 else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (namespaceURI ?? "", elementName) {
        case ("", "title"): self.item?.title = value
        case ("", "link"): self.item?.link = value
        case ("http://www.itunes.com/dtds/podcast-1.0.dtd", "episode"): self.item?.itunesEpisode = value
        case ("https://podcastindex.org/namespace/1.0", "episode"),
             ("https://github.com/Podcastindex-org/podcast-namespace/blob/main/docs/1.0.md", "episode"):
            self.item?.podcastEpisode = value
        default: break
        }
    }
}
