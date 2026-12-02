//
//  ShowDefaultsStore.swift
//  CastSnip
//
//  Settings → Show: the show name, authors and file prefix used to fill a new
//  episode's metadata, and to name the mix the multitrack editor makes.
//
//  Nothing about a particular show is committed. Until values are saved in
//  Settings → Show, the store starts from `ShowBuildDefaults`: a placeholder name,
//  no authors and no file prefix, so no file counts as "this show's" by accident.
//  A Debug build can start from your own show's values instead; see
//  Configs/Local.xcconfig.example. Release builds never do.
//

import AppKit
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

    private let defaults: UserDefaults

    /// Album (TALB): the show.
    var showName: String { didSet { defaults.set(showName, forKey: Self.showNameKey) } }
    /// Artist (TPE1): the hosts.
    var authors: String { didSet { defaults.set(authors, forKey: Self.authorsKey) } }
    /// File name prefix: the mix of episode 468 is `<prefix>468`.
    var filePrefix: String { didSet { defaults.set(filePrefix, forKey: Self.prefixKey) } }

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
    private(set) var artwork: NSImage?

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
        let d = EncodeFormat.showDefault
        encodeFormat = EncodeFormat(
            bitrate: defaults.object(forKey: Self.encodeBitrateKey) == nil ? d.bitrate
                : EncodeBitrate.resolved(defaults.integer(forKey: Self.encodeBitrateKey)),
            channels: EncodeChannels.resolved(defaults.string(forKey: Self.encodeChannelsKey)) ?? d.channels,
            sampleRate: defaults.object(forKey: Self.encodeSampleRateKey) == nil ? d.sampleRate
                : EncodeSampleRate.resolved(defaults.integer(forKey: Self.encodeSampleRateKey)))
        artwork = NSImage(contentsOf: artworkURL)
    }

    /// Copies the image file in as the show artwork.
    func setArtwork(from url: URL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let image = NSImage(contentsOf: url) else { throw CocoaError(.fileReadCorruptFile) }
        try setArtwork(image)
    }

    /// Stores `image` as the show artwork (JPEG).
    func setArtwork(_ image: NSImage) throws {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9])
        else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: artworkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try jpeg.write(to: artworkURL, options: .atomic)
        artwork = NSImage(data: jpeg)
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
