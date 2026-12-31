//
//  ChapterArtModel.swift
//  CastSnip
//
//  Chapter art candidates for the metadata inspector and the multitrack chapter panel.
//  On the Mac, each episode window has its own finder (`windowFinder`) and its own page
//  snapshotter, so two windows can snapshot at once. The iPad app and Settings → Chapter Art
//  use `shared`. The cache, chosen files, labels, and settings defaults stay app-wide, keyed
//  by the chapter's links.
//
//  - Candidates: the chapter's link first, then its notes topic's other links. Found in the
//    background (never blocks the UI) and cached in Application Support/AutoEdit/ChapterArt/Cache.
//  - Picks: the chosen square is kept in Application Support/AutoEdit/ChapterArt/Chosen (the
//    editor exports that path in the mix's sidecar; the metadata window sets the chapter image).
//  - Labels: picks, hides and generations go in Application Support/AutoEdit/ChapterArtLabels.
//  - Page: a snapshot of the chapter's linked page (a WKWebView, `PageSnapshotting`) joins the
//    strip after the article images, marked "Page", for pages whose picture is the page itself.
//  - Crop: any candidate with an original can be re-cropped by hand (`pickCrop`), undoable like a pick.
//  - Generation: only on request, with the provider and model from Settings → Chapter Art and
//    the key from the Keychain (or the environment).
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AutoEditChapterArt
import AutoEditKit
import ImagePlayground
import CryptoKit
import Foundation
import Observation

/// The chapter a strip is for: its links, and what goes in labels and generation prompts.
struct ChapterArtRequest: Equatable {
    var primary: URL?
    var secondary: [URL]
    var chapterTitle: String
    var topicHeading: String?
    /// "editor" or "metadata".
    var window: String
    var episode: String?

    init(primary: String?, secondary: [String], chapterTitle: String, topicHeading: String?, window: String, episode: String?) {
        let p = primary.flatMap(Self.webURL)
        self.primary = p
        var seen = Set(p.map { [$0] } ?? [])
        self.secondary = secondary.compactMap(Self.webURL).filter { seen.insert($0).inserted }
        if self.primary == nil, let first = self.secondary.first { self.primary = first; self.secondary.removeFirst() }
        self.chapterTitle = chapterTitle
        self.topicHeading = topicHeading
        self.window = window
        self.episode = episode
    }

    static func webURL(_ s: String) -> URL? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: t), let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http", u.host != nil else { return nil }
        return u
    }

    var hasLinks: Bool { primary != nil }

    /// The cache key: the links; a chapter without links keys on its title (generated art only).
    var key: String {
        if hasLinks { return ChapterArtCache.key(primary: primary, secondary: secondary) }
        let digest = SHA256.hash(data: Data(("title:" + chapterTitle).utf8)).map { String(format: "%02x", $0) }.joined()
        return "t" + digest.prefix(19)
    }
}

@MainActor
@Observable
final class ChapterArtModel {
    static let shared: ChapterArtModel = {
        let m = ChapterArtModel()
        m.snapshotter = WebPageSnapshotter()
        return m
    }()

    /// A Mac episode window's finder. In-memory strips and the page snapshotter belong to the
    /// window. Cache, labels, and Settings → Chapter Art stay on the shared defaults and folder.
    static func windowFinder() -> ChapterArtModel {
        let m = ChapterArtModel()
        m.snapshotter = WebPageSnapshotter()
        return m
    }

    struct Entry {
        var manifest: ChapterArtCache.Manifest?
        var loading = false
        var generating = false
        var snapshotting = false
        var message: String?
        /// Brief, non-error feedback ("Prompt copied …").
        var notice: String?
        /// Why Paste Image found nothing to use. Separate from `message`, which a finished lookup clears.
        var pasteHelp: String?
        /// Why Generate made nothing, shown with Copy Prompt and the art settings.
        var generateHelp: String?
        /// Configuration help is evaluated against the current settings when the entry is read.
        var showsGenerateBlocker = false
    }

    private(set) var entries: [String: Entry] = [:]
    /// Advances on every rejected paste, even when the help text is unchanged. It is kept here rather than
    /// on an entry because a chapter without links changes entries while its title is typed.
    private(set) var pasteHelpRevision = 0
    /// Metadata window: the image each chapter got from a strip (current while the chapter still shows it).
    @ObservationIgnored var pickedImages: [UUID: (url: URL, image: PlatformImage)] = [:]
    /// Settings → Chapter Art.
    var provider: ArtProvider {
        get { noteSettings(); access(keyPath: \.provider); return ArtProvider(rawValue: defaults.string(forKey: "chapterArt.provider") ?? "") ?? .gemini }
        set { withMutation(keyPath: \.provider) { defaults.set(newValue.rawValue, forKey: "chapterArt.provider") } }
    }

    // Test seams (no network, Keychain or model in tests)
    @ObservationIgnored var fetcher: any HTTPFetching = PoliteFetcher()
    @ObservationIgnored var makeGenerator: (ArtProvider, String?) throws -> any ChapterArtGenerator
    @ObservationIgnored var limit = 6
    /// Page snapshots (nil: none; a window finder uses its own WKWebView, tests a fake).
    @ObservationIgnored var snapshotter: (any PageSnapshotting)?
    /// Chapters whose page snapshot was tried this session (a failed snapshot isn't retried until Find Again).
    @ObservationIgnored private var snapshotTried: Set<String> = []
    /// The last hand crop kept per chapter and candidate ("<key>#<rank>").
    @ObservationIgnored private(set) var cropURLs: [String: URL] = [:]
    /// Files this finder kept for each request key since its candidates were last found. Find Images Again can
    /// give a rank to another image, so it discards the record when it replaces the candidates.
    @ObservationIgnored private var keptFiles: [String: Set<URL>] = [:]
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private let environment: [String: String]
    @ObservationIgnored private let directory: URL?
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var cacheWrites: [String: Task<Void, Never>] = [:]
    /// Bumped when chapter-art defaults change, including a write from another finder, so a
    /// window's strip refreshes after Settings → Chapter Art.
    private(set) var settingsRevision = 0
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?

    init(directory: URL? = nil, defaults: UserDefaults = .standard, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.directory = directory
        self.defaults = defaults
        self.environment = environment
        makeGenerator = { try ArtAPIKeys.generator($0, model: $1, environment: environment) }
        storedKey = { ArtAPIKeys.key(for: $0, environment: environment) }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.settingsRevision += 1 }
        }
    }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    /// Subscribe the caller to settings writes, whichever finder performed them.
    private func noteSettings() {
        access(keyPath: \.settingsRevision)
    }

    private var base: URL { (directory ?? TitleSuggestionModel.baseDirectory) }
    var cache: ChapterArtCache { ChapterArtCache(directory: base.appendingPathComponent("ChapterArt/Cache", isDirectory: true)) }
    var chosenDirectory: URL { base.appendingPathComponent("ChapterArt/Chosen", isDirectory: true) }
    var labelsDirectory: URL { base.appendingPathComponent("ChapterArtLabels", isDirectory: true) }

    // MARK: Settings: source and style

    /// Where Generate gets art: Image Playground (free, on this Mac, no key) or a keyed API provider.
    enum Source: Hashable, Identifiable {
        case imagePlayground
        case api(ArtProvider)
        var id: String { rawValue }
        var rawValue: String {
            switch self { case .imagePlayground: "imageplayground"; case .api(let p): p.rawValue }
        }
        init?(rawValue: String) {
            if rawValue == "imageplayground" { self = .imagePlayground } else if let p = ArtProvider(rawValue: rawValue) { self = .api(p) } else { return nil }
        }
        var displayName: String {
            switch self { case .imagePlayground: "Image Playground (on this \(DeviceName.short), free)"; case .api(let p): p.displayName }
        }
        static let all: [Source] = [.imagePlayground] + ArtProvider.allCases.map { .api($0) }
    }

    /// Whether Image Playground can run here (Apple Intelligence on a supported Mac). Tests replace it.
    @ObservationIgnored var playgroundAvailable: () -> Bool = { ImagePlaygroundViewController.isAvailable }

    /// Device-wide Apple Intelligence restrictions. The text model's download state is independent of Image Playground.
    #if os(iOS)
    @ObservationIgnored var appleIntelligence: () -> FeatureAvailability = { Capabilities.languageModel() }
    #else
    @ObservationIgnored var appleIntelligence: () -> FeatureAvailability = { .available }
    #endif

    static var playgroundUnavailable: String {
        #if os(macOS)
        "Image Playground isn't available on this Mac: it needs Apple Intelligence turned on (System Settings → Apple Intelligence & Siri)."
        #else
        "Image Playground isn't available on this iPad: it needs Apple Intelligence turned on (Settings → Apple Intelligence & Siri)."
        #endif
    }

    /// Settings → Chapter Art → Generate with. Image Playground by default when it's available,
    /// otherwise the chosen API provider.
    var source: Source {
        get {
            noteSettings()
            access(keyPath: \.source)
            if let s = defaults.string(forKey: "chapterArt.source").flatMap(Source.init(rawValue:)) { return s }
            return playgroundAvailable() ? .imagePlayground : .api(provider)
        }
        set {
            withMutation(keyPath: \.source) {
                defaults.set(newValue.rawValue, forKey: "chapterArt.source")
                if case .api(let p) = newValue { provider = p }
            }
        }
    }

    /// Image Playground styles offered in Settings (its style ids), closest to the house style first.
    static let playgroundStyles: [(id: String, name: String)] = [
        ("illustration", "Illustration"), ("animation", "Animation"), ("sketch", "Sketch"), ("externalProvider", "ChatGPT (via Apple Intelligence)"),
    ]

    /// The Image Playground style the sheet opens with (Illustration: flat and graphic, nearest the house style).
    var playgroundStyleID: String {
        get { noteSettings(); access(keyPath: \.playgroundStyleID); return defaults.string(forKey: "chapterArt.playgroundStyle") ?? "illustration" }
        set { withMutation(keyPath: \.playgroundStyleID) { defaults.set(newValue, forKey: "chapterArt.playgroundStyle") } }
    }

    var playgroundStyle: ImagePlaygroundStyle {
        switch playgroundStyleID {
        case "animation": .animation
        case "sketch": .sketch
        case "externalProvider": .externalProvider
        default: .illustration
        }
    }

    /// The full style used by Gemini, OpenAI and Copy Prompt.
    var styleText: String {
        get { noteSettings(); access(keyPath: \.styleText); return defaults.string(forKey: "chapterArt.style") ?? ArtPrompt.houseStyle }
        set {
            withMutation(keyPath: \.styleText) {
                let t = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty || t == ArtPrompt.houseStyle { defaults.removeObject(forKey: "chapterArt.style") } else { defaults.set(newValue, forKey: "chapterArt.style") }
            }
        }
    }

    var isHouseStyle: Bool { styleText.trimmingCharacters(in: .whitespacesAndNewlines) == ArtPrompt.houseStyle }
    func resetStyle() { styleText = ArtPrompt.houseStyle }

    /// The short style phrase Image Playground receives after the chapter title and topic.
    /// Defaults to the house style's first sentence.
    var playgroundPromptText: String {
        get {
            noteSettings()
            access(keyPath: \.playgroundPromptText)
            return defaults.string(forKey: "chapterArt.playgroundPrompt") ?? ArtPrompt.housePlaygroundPrompt
        }
        set {
            withMutation(keyPath: \.playgroundPromptText) {
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || trimmed == ArtPrompt.housePlaygroundPrompt {
                    defaults.removeObject(forKey: "chapterArt.playgroundPrompt")
                } else {
                    defaults.set(newValue, forKey: "chapterArt.playgroundPrompt")
                }
            }
        }
    }

    var isHousePlaygroundPrompt: Bool {
        playgroundPromptText.trimmingCharacters(in: .whitespacesAndNewlines) == ArtPrompt.housePlaygroundPrompt
    }
    func resetPlaygroundPrompt() { playgroundPromptText = ArtPrompt.housePlaygroundPrompt }

    // MARK: Settings

    func model(for p: ArtProvider) -> String {
        defaults.string(forKey: "chapterArt.model.\(p.rawValue)") ?? Self.models(p)[0]
    }

    func setModel(_ m: String, for p: ArtProvider) {
        withMutation(keyPath: \.provider) { defaults.set(m, forKey: "chapterArt.model.\(p.rawValue)") }
    }

    static func models(_ p: ArtProvider) -> [String] {
        switch p {
        case .gemini: GeminiImageGenerator.models
        case .openai: OpenAIImageGenerator.models
        }
    }

    /// Whether a key was saved here (or is in the environment). Never reads the Keychain, which
    /// can ask for permission: that happens only when generating.
    func hasKey(_ p: ArtProvider) -> Bool {
        noteSettings()
        access(keyPath: \.provider)
        #if os(macOS)   // the environment route is Mac-only; iPad keys live in its own Keychain
        if let k = environment[p.environmentKey], !k.isEmpty { return true }
        #endif
        return defaults.bool(forKey: "chapterArt.keySaved.\(p.rawValue)")
    }

    /// Save (or with an empty key, remove) a provider's key in the Keychain.
    @discardableResult
    func saveKey(_ key: String, for p: ArtProvider) -> Bool {
        let trimmed = ArtAPIKeys.clean(key)
        let status = keychainWrite(trimmed.isEmpty ? nil : trimmed, p)
        withMutation(keyPath: \.provider) { defaults.set(!trimmed.isEmpty && status == errSecSuccess, forKey: "chapterArt.keySaved.\(p.rawValue)") }
        keyChecks[p] = nil
        return status == errSecSuccess
    }

    // MARK: Key help (Settings → Chapter Art)

    /// The last Test Key result per provider (shown under its key field).
    private(set) var keyChecks: [ArtProvider: KeyCheckResult] = [:]
    /// Providers with a Test Key in flight.
    private(set) var checkingKeys: Set<ArtProvider> = []
    /// Keychain writes (tests replace it so nothing touches the login Keychain).
    @ObservationIgnored var keychainWrite: (String?, ArtProvider) -> OSStatus = { ArtAPIKeys.setKeychainKey($0, for: $1) }
    /// The key transport (tests pass a fake).
    @ObservationIgnored var keyTransport: any KeyCheckTransport = URLSessionKeyCheckTransport()
    /// The stored key (tests replace it; the app reads the Keychain only when asked to test).
    @ObservationIgnored var storedKey: (ArtProvider) -> String?

    /// Test `key` (or the saved key) with one cheap read of the provider's configured model.
    func testKey(_ p: ArtProvider, key: String? = nil) async {
        let k = key.map(ArtAPIKeys.clean).flatMap { $0.isEmpty ? nil : $0 } ?? storedKey(p)
        checkingKeys.insert(p)
        let result = await ArtAPIKeys.test(p, model: model(for: p), key: k ?? "", transport: keyTransport)
        keyChecks[p] = result
        checkingKeys.remove(p)
    }

    enum PasteOutcome: Equatable { case saved(ArtProvider, masked: String), unrecognized, empty, keychainFailed(ArtProvider) }

    /// A key from the clipboard: recognize the provider by its shape, save it to the Keychain,
    /// then test it. The key is never shown, only its last 4 characters.
    func pasteKey(_ text: String?) async -> PasteOutcome {
        let k = ArtAPIKeys.clean(text ?? "")
        guard !k.isEmpty else { return .empty }
        guard let p = ArtProvider.detect(key: k) else { return .unrecognized }
        guard saveKey(k, for: p) else { return .keychainFailed(p) }
        await testKey(p, key: k)
        return .saved(p, masked: ArtAPIKeys.masked(k))
    }

    // MARK: Candidates

    func entry(_ r: ChapterArtRequest) -> Entry? {
        guard var e = entries[r.key] else { return nil }
        if e.showsGenerateBlocker { e.generateHelp = generateBlocker }
        return e
    }

    /// Candidates shown for the chapter (hidden ones left out unless asked), best first; generated art last.
    func candidates(_ r: ChapterArtRequest, includeHidden: Bool = false) -> [ArtCandidate] {
        guard let m = entries[r.key]?.manifest else { return [] }
        return includeHidden ? m.candidates : m.candidates.filter { !m.hidden.contains($0.rank) }
    }

    func hiddenCount(_ r: ChapterArtRequest) -> Int { entries[r.key]?.manifest?.hidden.count ?? 0 }

    /// Show what's cached, else find candidates in the background (only for chapters with links).
    func load(_ r: ChapterArtRequest) {
        let key = r.key
        guard entries[key]?.manifest == nil, tasks[key] == nil else { return }
        entries[key, default: Entry()].loading = true
        let cache = self.cache
        tasks[key] = Task { [weak self] in
            let cached = await Task.detached(priority: .utility) { cache.load(key: key) }.value
            guard let self else { return }
            if let cached {
                self.tasks[key] = nil
                self.entries[key]?.manifest = cached
                self.entries[key]?.loading = false
                self.snapshotPage(r, key: key)
            } else if r.hasLinks {
                await self.find(r, key: key)
            } else {
                self.tasks[key] = nil
                self.entries[key]?.manifest = ChapterArtCache.Manifest(primary: r.primary, secondary: r.secondary, candidates: [])
                self.entries[key]?.loading = false
            }
        }
    }

    /// Forget the cached candidates and look again (keeps generated art).
    func findAgain(_ r: ChapterArtRequest) {
        let key = r.key
        guard r.hasLinks, tasks[key] == nil else { return }
        let generated = entries[key]?.manifest?.candidates.filter { $0.origin == .generated || $0.origin == .dropped } ?? []
        snapshotTried.remove(key)
        entries[key, default: Entry()].loading = true
        entries[key]?.message = nil
        entries[key]?.pasteHelp = nil
        tasks[key] = Task { [weak self] in await self?.find(r, key: key, keeping: generated) }
    }

    private func find(_ r: ChapterArtRequest, key: String, keeping generated: [ArtCandidate] = []) async {
        let finder = ChapterArtFinder(fetcher: fetcher), limit = self.limit
        let result = await Task.detached(priority: .userInitiated) {
            await finder.candidates(primary: r.primary, secondary: r.secondary, limit: limit)
        }.value
        var candidates = result.candidates
        var next = (candidates.map(\.rank).max() ?? 0) + 1
        for var g in generated { g.rank = next; next += 1; candidates.append(g) }
        var manifest = ChapterArtCache.Manifest(primary: r.primary, secondary: r.secondary, candidates: candidates,
                                                errors: result.pages.compactMap(\.error))
        manifest.pageDescription = result.description
        entries[key]?.message = nil
        if candidates.isEmpty {
            entries[key]?.message = manifest.errors.first.map { "No images found (\($0))." } ?? "No usable images on the linked pages."
        }
        keptFiles[key] = nil
        save(manifest, key: key, replacing: true)
        await cacheWrites[key]?.value
        tasks[key] = nil
        entries[key]?.loading = false
        snapshotPage(r, key: key)
    }

    /// Add a snapshot of the chapter's page to the strip (once per chapter; quietly skipped if it fails).
    private func snapshotPage(_ r: ChapterArtRequest, key: String) {
        guard let snapshotter, let page = r.primary, !snapshotTried.contains(key),
              entries[key]?.manifest?.candidates.contains(where: { $0.origin == .page }) != true else { return }
        snapshotTried.insert(key)
        entries[key, default: Entry()].snapshotting = true
        tasks[key + "#page"] = Task { [weak self] in
            defer { self?.tasks[key + "#page"] = nil; self?.entries[key]?.snapshotting = false }
            guard let shot = try? await snapshotter.snapshot(page) else { return }
            let made = await Task.detached(priority: .utility) { () -> (Data, Data, SquareCropper.Plan)? in
                guard let original = try? ArtImage.jpeg(shot.image, maxBytes: 900_000),
                      let sq = try? SquareCropper().square(shot.image, region: shot.square) else { return nil }
                return (original, sq.jpeg, sq.plan)
            }.value
            guard let self, let (original, square, plan) = made else { return }
            var m = self.entries[key]?.manifest ?? ChapterArtCache.Manifest(primary: r.primary, secondary: r.secondary, candidates: [])
            guard !m.candidates.contains(where: { $0.origin == .page }) else { return }
            let rank = (m.candidates.map(\.rank).max() ?? 0) + 1
            m.candidates.append(ArtCandidate(rank: rank, origin: .page, pageURL: page, imageURL: nil, source: nil, alt: nil,
                                             width: shot.image.width, height: shot.image.height, originalExtension: "jpg",
                                             plan: plan, original: original, square: square))
            self.entries[key]?.message = nil
            self.save(m, key: key)
            await self.cacheWrites[key]?.value
        }
    }

    /// Wait for background work (tests).
    func work() async {
        while let t = tasks.values.first { await t.value }
        for t in cacheWrites.values { await t.value }
    }

    // MARK: Decisions

    /// Keep metadata artwork beside other chosen JPEGs, with a distinct path for each picture
    /// so an undo or another chapter cannot lose its earlier art.
    static func keepMetadataImage(_ image: PlatformImage, in directory: URL) throws -> URL {
        guard let jpeg = ID3Writer.jpegData(from: image) else { throw CocoaError(.fileWriteUnknown) }
        let digest = SHA256.hash(data: jpeg).map { String(format: "%02x", $0) }.joined()
        let url = directory.appendingPathComponent("metadata-\(digest).jpg")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) { try jpeg.write(to: url, options: .atomic) }
        return url
    }

    /// The JPEG a candidate becomes when picked (the same path in both windows; `fit` = the whole image on a blurred square).
    func chosenURL(_ r: ChapterArtRequest, _ c: ArtCandidate, fit: Bool = false) -> URL {
        chosenDirectory.appendingPathComponent("\(r.key)-\(String(format: "%02d", c.rank))\(fit ? "-fit" : "").jpg")
    }

    /// Keep the candidate's square (or a fitted square from its original) as the chapter's picture; returns its file and image.
    func pick(_ c: ArtCandidate, for r: ChapterArtRequest, fit: Bool = false) -> (url: URL, image: PlatformImage)? {
        var jpeg = c.square
        if fit, !c.original.isEmpty, let made = try? SquareCropper().square(c.original, mode: .fit) { jpeg = made.jpeg }
        guard let image = PlatformImage(data: jpeg) else { return nil }
        let url = chosenURL(r, c, fit: fit)
        do {
            try FileManager.default.createDirectory(at: chosenDirectory, withIntermediateDirectories: true)
            try jpeg.write(to: url, options: .atomic)
        } catch {
            entries[r.key, default: Entry()].message = "Couldn't keep the image: \(error.localizedDescription)"
            return nil
        }
        keptFiles[r.key, default: []].insert(url)
        entries[r.key]?.notice = nil
        entries[r.key]?.pasteHelp = nil
        label(.pick, r, picked: c)
        return (url, image)
    }

    /// The JPEG a hand crop of a candidate becomes (one file per region, so undo keeps the earlier crop).
    func cropURL(_ r: ChapterArtRequest, _ c: ArtCandidate, region: CGRect) -> URL {
        let i = region.integral
        return chosenDirectory.appendingPathComponent(
            "\(r.key)-\(String(format: "%02d", c.rank))-crop-\(Int(i.minX))-\(Int(i.minY))-\(Int(i.width))-\(Int(i.height)).jpg")
    }

    /// Keep a hand-chosen region of the candidate's original (source pixels, top-left origin) as the chapter's picture.
    func pickCrop(_ c: ArtCandidate, for r: ChapterArtRequest, region: CGRect) -> (url: URL, image: PlatformImage)? {
        guard let source = ArtImage.decode(c.original) else {
            entries[r.key, default: Entry()].message = "The original image isn't available to crop."
            return nil
        }
        let made: Data
        do { made = try SquareCropper().square(source, region: region).jpeg } catch {
            entries[r.key, default: Entry()].message = "Couldn't crop: \(error.localizedDescription)"
            return nil
        }
        guard let image = PlatformImage(data: made) else { return nil }
        let url = cropURL(r, c, region: region)
        do {
            try FileManager.default.createDirectory(at: chosenDirectory, withIntermediateDirectories: true)
            try made.write(to: url, options: .atomic)
        } catch {
            entries[r.key, default: Entry()].message = "Couldn't keep the image: \(error.localizedDescription)"
            return nil
        }
        cropURLs["\(r.key)#\(c.rank)"] = url
        entries[r.key]?.pasteHelp = nil
        keptFiles[r.key, default: []].insert(url)
        label(.pick, r, picked: c, crop: region.integral)
        return (url, image)
    }

    /// Every file a candidate may have become (square, fitted, last hand crop), to tell which one a chapter shows.
    func pickedURLs(_ r: ChapterArtRequest, _ c: ArtCandidate) -> [URL] {
        [chosenURL(r, c), chosenURL(r, c, fit: true)] + (cropURLs["\(r.key)#\(c.rank)"].map { [$0] } ?? [])
    }

    /// The visible candidate the chapter shows now (its square, fitted or hand-cropped file kept by this finder
    /// since the candidates were last found), if any.
    func currentCandidate(_ r: ChapterArtRequest, isCurrent: (URL) -> Bool) -> ArtCandidate? {
        guard let kept = keptFiles[r.key] else { return nil }
        return candidates(r).first { c in pickedURLs(r, c).contains { kept.contains($0) && isCurrent($0) } }
    }

    /// Keeps the next visible candidate in strip order (wrapping to the first) as a square, then hides the
    /// candidate the chapter shows and hands the new picture to `onPick`. With no other visible candidate,
    /// hides the shown one and calls `onClear`. Returns the hidden candidate, or nil if the picture doesn't
    /// match a visible candidate or `pick` couldn't keep the replacement.
    @discardableResult
    func hideCurrent(_ r: ChapterArtRequest, isCurrent: (URL) -> Bool,
                     onPick: (ArtCandidate, URL, PlatformImage) -> Void, onClear: () -> Void) -> ArtCandidate? {
        guard let current = currentCandidate(r, isCurrent: isCurrent) else { return nil }
        let all = candidates(r, includeHidden: true)
        guard let index = all.firstIndex(where: { $0.rank == current.rank }) else { return nil }
        let visible = Set(candidates(r).map(\.rank))
        guard let next = (all[(index + 1)...] + all[..<index]).first(where: { visible.contains($0.rank) }) else {
            hide(current, for: r)
            onClear()
            return current
        }
        guard let (url, image) = pick(next, for: r) else { return nil }
        hide(current, for: r)
        onPick(next, url, image)
        return current
    }

    func hide(_ c: ArtCandidate, for r: ChapterArtRequest) {
        setHidden(c, for: r, hidden: true)
        label(.hide, r, picked: c)
    }

    func unhideAll(_ r: ChapterArtRequest) {
        guard var m = entries[r.key]?.manifest, !m.hidden.isEmpty else { return }
        m.hidden = []
        save(m, key: r.key)
        label(.unhide, r, picked: nil)
    }

    private func setHidden(_ c: ArtCandidate, for r: ChapterArtRequest, hidden: Bool) {
        guard var m = entries[r.key]?.manifest else { return }
        if hidden { if !m.hidden.contains(c.rank) { m.hidden.append(c.rank) } } else { m.hidden.removeAll { $0 == c.rank } }
        save(m, key: r.key)
    }

    /// The user chose their own image file for this chapter instead.
    func choseFile(for r: ChapterArtRequest) { label(.file, r, picked: nil) }

    private func save(_ m: ChapterArtCache.Manifest, key: String, replacing: Bool = false) {
        entries[key, default: Entry()].manifest = m
        let cache = self.cache
        // A later paste or page snapshot must not be overwritten by an earlier cache write.
        let previous = cacheWrites[key]
        cacheWrites[key] = Task.detached(priority: .utility) {
            await previous?.value
            if replacing { cache.remove(key: key) }
            try? cache.store(m, key: key)
        }
    }

    // MARK: Generation

    func canGenerate() -> Bool {
        switch source {
        case .imagePlayground: playgroundAvailable()
        case .api(let p): hasKey(p)
        }
    }

    /// Why Generate can't make art now, or nil when it can.
    var generateBlocker: String? {
        switch source {
        case .imagePlayground:
            let reason = appleIntelligence().reason
            if reason == .deviceNotEligible {
                return "Image Playground can't open. \(UnavailableReason.deviceNotEligible.description)"
            }
            guard playgroundAvailable() else { return Self.playgroundUnavailable }
            if reason == .appleIntelligenceNotEnabled {
                return "Image Playground can't open. \(UnavailableReason.appleIntelligenceNotEnabled.description)"
            }
            return nil
        case .api(let p):
            guard !hasKey(p) else { return nil }
            let chosen = defaults.string(forKey: "chapterArt.source").flatMap(Source.init(rawValue:)) != nil
            return (chosen ? "No" : "Image Playground isn't available on this \(DeviceName.short), and no")
                + " \(p.displayName) key is saved."
        }
    }

    /// Generate was tapped: true when Image Playground's sheet should open. A keyed service starts here.
    func startGenerating(_ r: ChapterArtRequest) -> Bool {
        if generateBlocker != nil {
            entries[r.key, default: Entry()].showsGenerateBlocker = true
            entries[r.key]?.generateHelp = nil
            return false
        }
        // The sheet opens without changing the strip. An earlier message goes when the sheet closes.
        if source == .imagePlayground { return true }
        clearGenerateHelp(r.key)
        generate(r)
        return false
    }

    /// Image Playground's sheet closed and gave no image.
    func playgroundClosedWithoutImage(_ r: ChapterArtRequest) {
        entries[r.key, default: Entry()].generateHelp =
            "Image Playground closed without an image. If it was empty, tap the wand once more, or use Copy Prompt."
        entries[r.key]?.showsGenerateBlocker = false
    }

    private func clearGenerateHelp(_ key: String) {
        entries[key]?.generateHelp = nil
        entries[key]?.showsGenerateBlocker = false
    }

    /// What the Generate button says it will use (tooltips).
    var generateDescription: String {
        switch source {
        case .imagePlayground: "Image Playground (\(Self.playgroundStyles.first { $0.id == playgroundStyleID }?.name ?? "Illustration"))"
        case .api(let p): "\(p.displayName) (\(model(for: p)))"
        }
    }

    /// Generate one image for the chapter with the chosen provider and model; it joins the strip, marked as generated.
    func generate(_ r: ChapterArtRequest) {
        let key = r.key
        guard entries[key]?.generating != true else { return }
        guard case .api(let p) = source else { return }   // Image Playground runs in its sheet
        let model = self.model(for: p)
        entries[key, default: Entry()].generating = true
        entries[key]?.message = nil
        let prompt = self.prompt(for: r)
        let make = makeGenerator
        Task { [weak self] in
            do {
                let generator = try make(p, model)
                var c = try await Task.detached(priority: .userInitiated) { try await generator.candidate(prompt, rank: 1) }.value
                guard let self else { return }
                while let task = self.tasks[key] { await task.value }
                var m = self.entries[key]?.manifest ?? ChapterArtCache.Manifest(primary: r.primary, secondary: r.secondary, candidates: [])
                c.rank = (m.candidates.map(\.rank).max() ?? 0) + 1
                m.candidates.append(c)
                self.entries[key]?.generating = false
                self.save(m, key: key)
                self.label(.generate, r, picked: c)
            } catch {
                guard let self else { return }
                self.entries[key]?.generating = false
                let advice = (error as? ArtGenerationError)?.advice.map { " " + $0 } ?? ""
                self.entries[key]?.message = error.localizedDescription + advice
                if case .missingKey(let provider)? = error as? ArtGenerationError {
                    self.defaults.set(false, forKey: "chapterArt.keySaved.\(provider.rawValue)")
                    #if os(iOS)
                    self.entries[key]?.message = nil
                    #endif
                    if self.source == .api(provider) {
                        self.entries[key]?.showsGenerateBlocker = true
                        self.entries[key]?.generateHelp = nil
                    }
                }
                self.label(.generate, r, picked: nil, error: error.localizedDescription)
            }
        }
    }

    // MARK: Image Playground (its sheet makes the image; the strip presents it on the Mac, PlaygroundSheet on iPad)
    //
    // The sheet (imagePlaygroundSheet) rather than ImageCreator: ImageCreator is deprecated in macOS 27
    // ("Use ImagePlaygroundViewController or imagePlaygroundSheet") and returned .notSupported on this
    // Mac (macOS 27.0.1, Apple Intelligence on) from both a CLI and a signed foreground app, while
    // ImagePlaygroundViewController.isAvailable is true. The sheet also works on iPadOS.

    /// The Image Playground sheet opens with the chapter title, topic and the Image Playground prompt.
    func playgroundConcepts(for r: ChapterArtRequest) -> [String] {
        var artPrompt = prompt(for: r)
        artPrompt.playgroundPrompt = playgroundPromptText
        return artPrompt.playgroundConcepts
    }

    /// The image Image Playground's sheet produced: squared, kept with its original, added to the strip
    /// as generated art, and picked (the caller hands it to onPick, so it's undoable).
    func addPlaygroundImage(_ data: Data, for r: ChapterArtRequest, prompt: String? = nil,
                            styleID: String? = nil) -> (candidate: ArtCandidate, url: URL, image: PlatformImage)? {
        let key = r.key
        clearGenerateHelp(key)
        let rank = (entries[key]?.manifest?.candidates.map(\.rank).max() ?? 0) + 1
        let c: ArtCandidate
        do {
            c = try ArtCandidate.generated(data, rank: rank, generator: "imageplayground:\(styleID ?? playgroundStyleID)",
                                           prompt: prompt ?? playgroundConcepts(for: r).joined(separator: " | "))
        } catch {
            entries[key, default: Entry()].message = "Couldn't use the Image Playground image: \(error.localizedDescription)"
            return nil
        }
        var m = entries[key]?.manifest ?? ChapterArtCache.Manifest(primary: r.primary, secondary: r.secondary, candidates: [])
        m.candidates.append(c)
        save(m, key: key)
        entries[key]?.message = nil
        entries[key]?.notice = nil
        label(.generate, r, picked: c)
        guard let (url, image) = pick(c, for: r) else { return nil }
        return (c, url, image)
    }

    /// The sheet returned a file that couldn't be read.
    func reportPlaygroundFailure(_ r: ChapterArtRequest, _ why: String) {
        clearGenerateHelp(r.key)
        entries[r.key, default: Entry()].message = "Image Playground: \(why)"
        label(.generate, r, picked: nil, error: why)
    }

    // MARK: Prompt and own images (use the Gemini app / ChatGPT subscription instead of an API key)

    /// The prompt Generate sends for this chapter (and Copy Prompt copies), built in one place.
    func prompt(for r: ChapterArtRequest) -> ArtPrompt {
        ArtPrompt(chapterTitle: r.chapterTitle, topicHeading: r.topicHeading,
                  articleDescription: entries[r.key]?.manifest?.pageDescription, style: styleText)
    }

    /// The text Copy Prompt puts on the clipboard: the Generate prompt for a chat app, with the article link.
    func chatPrompt(for r: ChapterArtRequest) -> String {
        prompt(for: r).chatText(articleURL: r.primary?.absoluteString)
    }

    static let copiedNotice = "Prompt copied — paste into Gemini or ChatGPT, then drop the image here."

    /// Copy the chapter's prompt for the Gemini app or ChatGPT (no key needed).
    func copyPrompt(_ r: ChapterArtRequest, pasteboard: PlatformPasteboard = .general) {
        pasteboard.setString(chatPrompt(for: r))
        entries[r.key, default: Entry()].notice = Self.copiedNotice
        clearGenerateHelp(r.key)
        clearPasteHelp(r)
        label(.copyPrompt, r, picked: nil)
    }

    /// The user's own image (dropped or pasted onto the strip): squared, kept with its original, added to
    /// the strip, and picked (the caller hands the result to the strip's onPick, so it's undoable).
    func addOwnImage(_ data: Data, for r: ChapterArtRequest) -> (candidate: ArtCandidate, url: URL, image: PlatformImage)? {
        let key = r.key
        let rank = (entries[key]?.manifest?.candidates.map(\.rank).max() ?? 0) + 1
        let c: ArtCandidate
        do {
            c = try ArtCandidate.dropped(data, rank: rank, note: "your image")
        } catch {
            entries[key, default: Entry()].message = "Couldn't use that image: \(error.localizedDescription)"
            return nil
        }
        var m = entries[key]?.manifest ?? ChapterArtCache.Manifest(primary: r.primary, secondary: r.secondary, candidates: [])
        m.candidates.append(c)
        save(m, key: key)
        entries[key]?.message = nil
        entries[key]?.notice = nil
        clearGenerateHelp(key)
        guard let (url, image) = pick(c, for: r) else { return nil }
        return (c, url, image)
    }

    /// Paste Image: the clipboard's image, added and picked as a dropped one is.
    /// `whenRead` runs once a usable image was read; `whileWanted` is asked after the lookup.
    /// `onRejected` gets the explanation when the clipboard has no usable image (iPad).
    func pasteOwnImage(for r: ChapterArtRequest, from pasteboard: PlatformPasteboard = .general,
                       onRejected: @MainActor (String) -> Void = { _ in },
                       whenRead: () -> Void = {}, whileWanted: () -> Bool = { true })
        async -> (candidate: ArtCandidate, url: URL, image: PlatformImage)? {
        guard let data = ArtDrop.imageData(from: pasteboard) else {
            #if os(macOS)
            entries[r.key, default: Entry()].message = "The clipboard has no image to use."
            #else
            let help = Self.pasteHelpText(for: pasteboard.contentKind)
            entries[r.key, default: Entry()].pasteHelp = help
            pasteHelpRevision &+= 1
            onRejected(help)
            #endif
            return nil
        }
        entries[r.key]?.pasteHelp = nil
        // Read the clipboard now, then wait for the request's manifest before assigning a rank.
        whenRead()
        load(r)
        while let task = tasks[r.key] { await task.value }
        guard whileWanted() else { return nil }
        return addOwnImage(data, for: r)
    }

    /// Names the kind of thing on the clipboard, never what it says.
    static func pasteHelpText(for kind: PlatformPasteboard.ContentKind) -> String {
        let found = switch kind {
        case .empty: "The clipboard is empty."
        case .image: "The clipboard's image couldn't be read. If asked, allow the paste."
        case .file: "The clipboard has a file that can't be used as an image."
        case .link: "The clipboard has a link, not an image."
        case .text: "The clipboard has text, not an image."
        case .other: "The clipboard has no image to use."
        }
        return found + " Copy the image itself, then choose Paste Image again."
    }

    /// The chapter got its picture another way.
    func clearPasteHelp(_ r: ChapterArtRequest) { entries[r.key]?.pasteHelp = nil }

    /// A drop that held no usable image.
    func reportUnusableDrop(_ r: ChapterArtRequest) {
        entries[r.key, default: Entry()].message = "That drop had no image. Drag the image itself (or its file) onto the strip."
    }

    // MARK: Labels

    private func label(_ action: ChapterArtLabel.Action, _ r: ChapterArtRequest, picked: ArtCandidate?, error: String? = nil,
                       crop: CGRect? = nil) {
        let l = ChapterArtLabel(app: "CastSnip", window: r.window, action: action, chapterTitle: r.chapterTitle,
                                chapterURL: r.primary?.absoluteString, topicHeading: r.topicHeading, episode: r.episode,
                                offered: candidates(r, includeHidden: true), picked: picked, error: error, crop: crop)
        try? l.append(in: labelsDirectory)
    }
}

/// "Mac" or "iPad", for labels that name the device.
enum DeviceName {
    static var short: String {
        #if os(macOS)
        "Mac"
        #else
        "iPad"
        #endif
    }
}
