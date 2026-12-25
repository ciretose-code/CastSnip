//
//  ChapterArtStrip.swift
//  CastSnip
//
//  Chapter art candidates as a row of squares, the same in the metadata window's chapter
//  inspector and the multitrack editor's chapter panel. Click a square to use it; the
//  context menu fits the whole image instead, opens the crop sheet (a hand-placed square),
//  hides it, or opens its page. "Page" squares are snapshots of the linked page itself.
//  Chapter ▸ Hide This Art (⇧⌘H) hides the square the chapter shows and uses the next one.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AutoEditChapterArt
import AutoEditKit
import ImagePlayground
import SwiftUI
import UniformTypeIdentifiers

struct ChapterArtStrip: View {
    let request: ChapterArtRequest
    @Environment(ChapterArtModel.self) private var model
    /// Whether the chapter's picture now is this kept file (a candidate's square, fitted or hand-cropped JPEG).
    let isCurrent: (URL) -> Bool
    /// The picked image (already kept on disk at `url`) for the chapter.
    let onPick: (ArtCandidate, URL, PlatformImage) -> Void
    /// Clear the chapter's picture (undoable), when Hide This Art leaves no visible candidate.
    let onClear: () -> Void
    /// The caller owns the paste so it can validate the chapter after the lookup.
    let onPaste: @MainActor (PlatformPasteboard) async -> Void
    /// Whether the chapter is still in the open document. Asked when Image Playground returns an image on iPad.
    let isInDocument: () -> Bool
    #if os(iOS)
    var touchControls = true
    #else
    var touchControls = false
    #endif
    @Environment(\.isEnabled) private var isEnabled

    static let thumb: CGFloat = 64
    #if os(iOS)
    static let pasteHelpID = "chapter-art-paste-help"
    #endif
    @State private var showHidden = false
    @State private var cropping: CropTarget?
    @State private var dropTargeted = false
    #if os(macOS)
    @State private var showPlayground = false
    #else
    @State private var showArtSettings = false
    @Environment(PlaygroundPresenter.self) private var playground: PlaygroundPresenter?
    @Environment(\.playgroundInspectorHost) private var playgroundInspectorHost
    #endif

    struct CropTarget: Identifiable {
        let id = UUID()
        let candidate: ArtCandidate
    }

    var body: some View {
        let entry = model.entry(request)
        let candidates = model.candidates(request, includeHidden: showHidden)
        VStack(alignment: .leading, spacing: 4) {
            if touchControls {
                HStack(spacing: 6) {
                    Text("Art").font(.caption).foregroundStyle(.secondary)
                    artStatus
                }
                HStack(spacing: 6) {
                    copyPromptButton
                    generateButton
                    menu
                    Spacer(minLength: 0)
                }
            } else {
                HStack(spacing: 6) {
                    Text("Art").font(.caption).foregroundStyle(.secondary)
                    artStatus
                    Spacer()
                    copyPromptButton
                    generateButton
                    menu
                }
            }
            if !candidates.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(candidates, id: \.rank) { c in tile(c, hidden: entry?.manifest?.hidden.contains(c.rank) == true) }
                    }
                    .padding(.vertical, 2)
                }
                .frame(height: Self.thumb + 6)
                #if os(iOS)
                .chapterDetailFrame("artTiles")
                #endif
            } else if entry != nil, entry?.loading != true, !request.hasLinks {
                Text("No link for this chapter: add one to find article images, generate art, or drop an image here.")
                    .font(.caption2).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            }
            #if os(iOS)
            if let help = entry?.pasteHelp {
                Text(help).font(.caption2).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .chapterDetailFrame("pasteHelp")
                    .id(Self.pasteHelpID)
            }
            #endif
            if let m = entry?.message {
                Text(m).font(.caption2).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if let n = entry?.notice {
                Text(n).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            #if os(iOS)
            if let why = entry?.generateHelp { generateHelp(why) }
            #endif
        }
        .padding(dropTargeted ? 3 : 0)
        .background {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.12))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2))
            }
        }
        .contentShape(Rectangle())
        .onDrop(of: ArtDrop.types, isTargeted: $dropTargeted) { providers in
            Task { @MainActor in
                if let data = await ArtDrop.imageData(from: providers) { addOwn(data) }
                else { model.reportUnusableDrop(request) }
            }
            return true
        }
        .onAppear { model.load(request) }
        .onChange(of: request.key) { model.load(request) }
        .focusedSceneValue(\.hideCurrentChapterArt, hideCurrentAction)
        #if os(macOS)
        .imagePlaygroundSheet(isPresented: $showPlayground,
                              concepts: model.playgroundConcepts(for: request).map { ImagePlaygroundConcept.text($0) },
                              onCompletion: { url in Self.addPlayground(url, for: request, model: model, onPick: onPick) })
        .imagePlaygroundGenerationStyle(model.playgroundStyle, in: [.illustration, .animation, .sketch, .externalProvider])
        #endif
        #if os(iOS)
        .sheet(isPresented: $showArtSettings) {
            NavigationStack {
                ChapterArtSettingsView(model: model)
                    .navigationTitle("Chapter Art")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { showArtSettings = false } }
                    }
            }
            .sheetHosts()
        }
        #endif
        .sheet(item: $cropping) { target in
            let c = target.candidate
            if let image = ArtImage.decode(c.original) {
                ChapterArtCropSheet(image: image, initial: ChapterArtCropSheet.initialRegion(for: c, in: image)) { region in
                    cropping = nil
                    if let region, let (url, picked) = model.pickCrop(c, for: request, region: region) { onPick(c, url, picked) }
                }
                .sheetHosts()
            }
        }
    }

    @ViewBuilder private var artStatus: some View {
        let entry = model.entry(request)
        if entry?.loading == true {
            ProgressView().controlSize(.mini)
            Text("Finding images…").font(.caption2).foregroundStyle(.secondary)
        } else if entry?.generating == true {
            ProgressView().controlSize(.mini)
            Text("Generating…").font(.caption2).foregroundStyle(.secondary)
        } else if entry?.snapshotting == true {
            ProgressView().controlSize(.mini)
            Text("Snapshotting page…").font(.caption2).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func tile(_ c: ArtCandidate, hidden: Bool) -> some View {
        let current = model.pickedURLs(request, c).contains(where: isCurrent)
        Button {
            use(c, fit: false)
        } label: {
            ZStack(alignment: .topTrailing) {
                if let img = PlatformImage(data: c.square) {
                    Image(platformImage: img).resizable().interpolation(.medium).aspectRatio(1, contentMode: .fill)
                        .frame(width: Self.thumb, height: Self.thumb).clipped()
                } else {
                    Color.secondary.opacity(0.2).frame(width: Self.thumb, height: Self.thumb)
                }
                if c.origin == .generated {
                    Text("AI").font(.system(size: 9, weight: .bold)).padding(.horizontal, 3).padding(.vertical, 1)
                        .background(.purple, in: RoundedRectangle(cornerRadius: 3)).foregroundStyle(.white).padding(2)
                } else if c.origin == .page {
                    Text("Page").font(.system(size: 9, weight: .bold)).padding(.horizontal, 3).padding(.vertical, 1)
                        .background(.gray, in: RoundedRectangle(cornerRadius: 3)).foregroundStyle(.white).padding(2)
                } else if c.origin == .dropped {
                    Text("Yours").font(.system(size: 9, weight: .bold)).padding(.horizontal, 3).padding(.vertical, 1)
                        .background(.teal, in: RoundedRectangle(cornerRadius: 3)).foregroundStyle(.white).padding(2)
                }
                if current {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 13)).foregroundStyle(.white, .green)
                        .padding(2).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
            }
            .frame(width: Self.thumb, height: Self.thumb)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(current ? Color.green : Color.secondary.opacity(0.3), lineWidth: current ? 2 : 1))
            .opacity(hidden ? 0.35 : 1)
        }
        .buttonStyle(.plain)
        .help(help(c))
        .accessibilityLabel("Use chapter art \(c.rank)" + (c.origin == .generated ? " (generated)" : c.origin == .page ? " (page snapshot)"
                                                          : c.origin == .dropped ? " (your image)" : ""))
        .contextMenu {
            Button("Use This Square") { use(c, fit: false) }
            if !c.original.isEmpty {
                Button("Use Whole Image (Fit)") { use(c, fit: true) }
                Button("Adjust Crop…") { cropping = CropTarget(candidate: c) }
            }
            Divider()
            if !hidden { Button("Hide (Not This One)") { model.hide(c, for: request) } }
            if let page = c.pageURL { Button("Open Article") { PlatformWorkspace.open(page) } }
            if let img = c.imageURL { Button("Open Original Image") { PlatformWorkspace.open(img) } }
            #if os(iOS)
            Divider()
            Button("Paste Image", systemImage: "doc.on.clipboard") { pasteImage() }
            #endif
        }
    }

    private func use(_ c: ArtCandidate, fit: Bool) {
        if let (url, image) = model.pick(c, for: request, fit: fit) { onPick(c, url, image) }
    }

    /// Hide This Art for the Chapter menu, available when the strip is enabled and shows a visible candidate as current.
    private var hideCurrentAction: (() -> Void)? {
        guard isEnabled, model.currentCandidate(request, isCurrent: isCurrent) != nil else { return nil }
        return { hideCurrent() }
    }

    private func hideCurrent() {
        model.hideCurrent(request, isCurrent: isCurrent, onPick: onPick, onClear: onClear)
    }

    /// A dropped or pasted image: joins the strip as "Yours" and becomes the chapter's art (undoable via onPick).
    private func addOwn(_ data: Data) {
        if let added = model.addOwnImage(data, for: request) { onPick(added.candidate, added.url, added.image) }
    }

    /// The image Image Playground's sheet saved: joins the strip (AI badge) and becomes the chapter's art.
    private static func addPlayground(_ url: URL, for request: ChapterArtRequest, model: ChapterArtModel, prompt: String? = nil,
                                      styleID: String? = nil,
                                      onPick: (ArtCandidate, URL, PlatformImage) -> Void) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { model.reportPlaygroundFailure(request, "couldn't read the image it made."); return }
        if let added = model.addPlaygroundImage(data, for: request, prompt: prompt, styleID: styleID) { onPick(added.candidate, added.url, added.image) }
    }

    #if os(iOS)
    /// Fixes this chapter, its concepts and the style for one use of Image Playground.
    func playgroundSession(model: ChapterArtModel) -> PlaygroundSession {
        let concepts = model.playgroundConcepts(for: request), styleID = model.playgroundStyleID
        return PlaygroundSession(concepts: concepts, style: model.playgroundStyle, available: model.playgroundAvailable(),
                                 onImage: { [request, onPick, isInDocument] url in
            guard isInDocument() else { return }
            Self.addPlayground(url, for: request, model: model, prompt: concepts.joined(separator: " | "),
                               styleID: styleID, onPick: onPick)
        }, onCloseWithoutImage: { [request] in
            model.playgroundClosedWithoutImage(request)
        })
    }

    private func openPlayground() {
        // A narrow window shows the inspector as a sheet, and the root can't present another over it.
        let inspectorIsSheet = PlatformWorkspace.frontViewController()?.presentingViewController != nil
        let host = inspectorIsSheet ? (playgroundInspectorHost ?? .window) : .window
        playground?.open(playgroundSession(model: model), at: host)
    }
    #endif

    private func pasteImage() {
        Task { await onPaste(.general) }
    }

    private func help(_ c: ArtCandidate) -> String {
        if c.origin == .generated {
            let by = c.generator.map { $0.hasPrefix("imageplayground:") ? "Image Playground (\($0.dropFirst("imageplayground:".count)))" : $0 }
            return "Generated by \(by ?? "an image model"). Click to use it."
        }
        if c.origin == .dropped { return "Your image (dropped or pasted here). Click to use it; right-click to adjust the crop." }
        if c.origin == .page {
            return "A snapshot of \(c.pageURL?.host() ?? "the linked page") from its headline down. Click to use it; right-click to adjust the crop."
        }
        let from = c.pageURL?.host() ?? "the article"
        let kind = c.origin == .primary ? "the chapter's link" : "a related link"
        return "From \(from) (\(kind)), \(c.width)×\(c.height). Click to use this square; right-click to adjust the crop or fit the whole image."
    }

    private var copyPromptButton: some View {
        Button {
            model.copyPrompt(request)
        } label: {
            Label("Copy Prompt", systemImage: "doc.on.clipboard")
                .frame(minWidth: touchControls ? 44 : nil, minHeight: touchControls ? 44 : nil)
                .contentShape(Rectangle())
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .disabled(request.chapterTitle.isEmpty)
        .help("Copy Prompt: copies this chapter's art prompt to paste into the Gemini app or ChatGPT (no API key needed). "
              + "Then drag the image you like onto this strip.")
    }

    private var generateButton: some View {
        let can = model.canGenerate()
        return Button {
            #if os(macOS)
            showPlayground = model.startGenerating(request)
            #else
            if model.startGenerating(request) { openPlayground() }
            #endif
        } label: {
            Label("Generate", systemImage: "wand.and.stars")
                .frame(minWidth: touchControls ? 44 : nil, minHeight: touchControls ? 44 : nil)
                .contentShape(Rectangle())
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .disabled((!can && !touchControls) || model.entry(request)?.generating == true || request.chapterTitle.isEmpty)
        #if os(iOS)
        .chapterDetailFrame("generate")
        #endif
        .help(can ? "Generate art for this chapter with \(model.generateDescription), in the style set in Settings → Chapter Art"
                  : model.source == .imagePlayground
                    ? (model.generateBlocker ?? ChapterArtModel.playgroundUnavailable)
                    : "Add a \(model.provider.displayName) key in Settings → Chapter Art to generate art")
    }

    #if os(iOS)
    private func generateHelp(_ why: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(why).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button { model.copyPrompt(request) } label: { Text("Copy Prompt").frame(minHeight: 44) }
                Button { showArtSettings = true } label: { Text("Art Settings…").frame(minHeight: 44) }
            }
            .buttonStyle(.bordered)
        }
        .chapterDetailFrame("generateHelp")
    }
    #endif

    private var menu: some View {
        Menu {
            Button("Find Images Again") { model.findAgain(request) }.disabled(!request.hasLinks)
            Toggle("Show Hidden (\(model.hiddenCount(request)))", isOn: $showHidden).disabled(model.hiddenCount(request) == 0)
            Button("Unhide All") { model.unhideAll(request); showHidden = false }.disabled(model.hiddenCount(request) == 0)
            Divider()
            Button("Copy Prompt for Gemini or ChatGPT") { model.copyPrompt(request) }.disabled(request.chapterTitle.isEmpty)
            Button("Paste Image") { pasteImage() }
        } label: {
            Image(systemName: "ellipsis.circle")
                .frame(minWidth: touchControls ? 44 : nil, minHeight: touchControls ? 44 : nil)
                .contentShape(Rectangle())
        }
        .borderlessMenuStyle().menuIndicator(.hidden).fixedSize()
        .help("Chapter art options")
    }
}

/// The metadata window's chapter inspector: candidates for the chapter's link and its notes
/// topic's links. Picking sets the chapter image (undoable), as choosing a file does.
struct ChapterArtSection: View {
    @Environment(AudioFile.self) private var audioFile
    @Environment(Workspace.self) private var workspace
    @Environment(ChapterArtModel.self) private var model
    @Environment(\.undoManager) private var undoManager
    let chapter: Chapter
    let titles: ChapterTitlesModel

    static func request(for chapter: Chapter, in audioFile: AudioFile, titles: ChapterTitlesModel) -> ChapterArtRequest {
        let ranges = ChapterTitlesModel.ranges(audioFile.podcast.chapters, durationMillis: audioFile.podcast.durationInMillis)
        let topic = ranges.first { $0.id == chapter.id }.flatMap { titles.topic(for: $0)?.topic }
        return ChapterArtRequest(primary: chapter.url, secondary: topic?.links.map(\.url) ?? [], chapterTitle: chapter.title,
                                 topicHeading: topic?.heading, window: "metadata",
                                 episode: audioFile.podcast.url?.deletingPathExtension().lastPathComponent)
    }

    var body: some View {
        Section {
            Self.strip(for: chapter, in: audioFile, workspace: workspace, titles: titles, model: model, undoManager: undoManager)
        }
    }

    @MainActor
    static func strip(for chapter: Chapter, in audioFile: AudioFile, workspace: Workspace, titles: ChapterTitlesModel, model: ChapterArtModel,
                      undoManager: UndoManager?) -> ChapterArtStrip {
        let podcast = audioFile.podcast
        return ChapterArtStrip(request: request(for: chapter, in: audioFile, titles: titles), isCurrent: { url in
            guard let p = model.pickedImages[chapter.id], let image = chapter.image else { return false }
            return p.image === image && p.url == url
        }, onPick: { _, url, image in
            setArt(ArtState(image: image, pick: (url, image)), for: chapter, in: audioFile, model: model, undoManager: undoManager)
        }, onClear: {
            setArt(ArtState(image: nil, pick: nil), for: chapter, in: audioFile, model: model, undoManager: undoManager)
        }, onPaste: { board in
            await pasteImage(for: chapter, in: audioFile, titles: titles, model: model, undoManager: undoManager, from: board)
        }, isInDocument: { [weak audioFile, weak podcast, weak workspace] in
            guard let audioFile, let podcast, let workspace else { return false }
            return workspace.multitrack == nil && audioFile.podcast === podcast
                && podcast.chapters.contains { $0 === chapter }
                && !audioFile.isLoading && audioFile.readOnlyReason == nil
        })
    }

    /// The chapter image and which candidate it came from, swapped as one undoable change.
    struct ArtState {
        var image: PlatformImage?
        var pick: (url: URL, image: PlatformImage)?
    }

    /// Set (undo/redo-symmetric) the chapter's art and the pick it came from.
    @MainActor
    static func setArt(_ state: ArtState, for chapter: Chapter, in audioFile: AudioFile, model: ChapterArtModel,
                       undoManager: UndoManager?) {
        let before = ArtState(image: chapter.image, pick: model.pickedImages[chapter.id])
        MetadataUndo.perform(state, old: before, target: audioFile, undoManager: undoManager, actionName: "Chapter Art") { audioFile, s in
            model.pickedImages[chapter.id] = s.pick
            if let i = s.image { audioFile.setImage(i, for: chapter) } else { chapter.image = nil; audioFile.markAsModified() }
        }
    }

    /// Paste Image on the chapter's picture: the strip's paste, as one undoable change.
    @MainActor
    static func pasteImage(for chapter: Chapter, in audioFile: AudioFile, titles: ChapterTitlesModel, model: ChapterArtModel,
                           undoManager: UndoManager?, from pasteboard: PlatformPasteboard = .general) async {
        let request = Self.request(for: chapter, in: audioFile, titles: titles)
        let podcast = audioFile.podcast
        guard podcast.chapters.contains(where: { $0 === chapter }) else { return }
        var revision = chapter.artworkRevision
        func isCurrent() -> Bool {
            audioFile.podcast === podcast && podcast.chapters.contains(where: { $0 === chapter })
                && chapter.artworkRevision == revision && !audioFile.isLoading && audioFile.readOnlyReason == nil
        }
        // A paste without an image leaves an earlier one that is still waiting alone.
        // An alert is visible wherever the inspector is scrolled.
        guard let added = await model.pasteOwnImage(for: request, from: pasteboard, onRejected: {
            PlatformDialog.inform("No Image Pasted", message: $0)
        }, whenRead: {
            chapter.artworkRevision &+= 1
            revision = chapter.artworkRevision
        }, whileWanted: isCurrent),
              isCurrent() else { return }
        setArt(ArtState(image: added.image, pick: (added.url, added.image)), for: chapter, in: audioFile, model: model,
               undoManager: undoManager)
    }
}

/// The multitrack editor's chapter panel: the same strip; the pick is kept on the chapter mark
/// (undoable) and goes into the mix's sidecar, so Mix & Finish shows it on the chapter.
struct ChapterArtEditorSection: View {
    let mark: ChapterMark
    let model: MultitrackEditorModel
    /// The title as typed so far (for prompts and labels).
    let title: String
    @Environment(ChapterArtModel.self) private var art
    #if os(iOS)
    var onPasteHelp: () -> Void = {}
    #endif

    private var request: ChapterArtRequest {
        let topic = model.topic(for: mark)
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return ChapterArtRequest(primary: mark.url, secondary: topic?.links.map(\.url) ?? [],
                                 chapterTitle: t.isEmpty ? (topic?.heading ?? mark.title) : t, topicHeading: topic?.heading,
                                 window: "editor", episode: model.episodeLabel)
    }

    var body: some View {
        #if os(iOS)
        VStack(alignment: .leading, spacing: 6) {
            currentArt
            strip
        }
        .onChange(of: art.pasteHelpRevision) {
            if art.entry(request)?.pasteHelp != nil { onPasteHelp() }
        }
        #else
        HStack(alignment: .top, spacing: 6) {
            currentArt
            strip
        }
        #endif
    }

    private var touchControls: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }

    @ViewBuilder private var currentArt: some View {
        if let path = mark.artPath, let image = PlatformImage(contentsOfFile: path) {
            Image(platformImage: image).resizable().aspectRatio(1, contentMode: .fill)
                .frame(width: ChapterArtStrip.thumb, height: ChapterArtStrip.thumb)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(alignment: .topTrailing) {
                    Button { model.setChapterArt(mark.id, path: nil, source: nil, imageURL: nil) } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.white, .black.opacity(0.6))
                            .frame(minWidth: touchControls ? 44 : nil, minHeight: touchControls ? 44 : nil)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).padding(2).help("Remove this chapter's art")
                }
                .padding(.top, touchControls ? 0 : 18)
                .help("This chapter's art (goes into the mix)")
        }
    }

    var strip: ChapterArtStrip {
        let model = self.model, id = mark.id
        return ChapterArtStrip(request: request, isCurrent: { url in
            mark.artPath == url.path
        }, onPick: { [weak model] c, url, _ in
            model?.setChapterArt(id, path: url.path, source: c.origin.rawValue, imageURL: c.imageURL?.absoluteString)
        }, onClear: {
            model.setChapterArt(id, path: nil, source: nil, imageURL: nil)
        }, onPaste: { board in
            if let added = await art.pasteOwnImage(for: request, from: board) {
                model.setChapterArt(mark.id, path: added.url.path, source: added.candidate.origin.rawValue,
                                    imageURL: added.candidate.imageURL?.absoluteString)
            }
        }, isInDocument: { [weak model] in
            guard let model, !model.isClosed else { return false }
            return model.plan?.chapters.contains { $0.id == id } == true
        }, touchControls: touchControls)
    }
}


/// Reading an image from a drop (Finder file, image data, or a browser image drag) or the clipboard.
enum ArtDrop {
    static let types: [UTType] = [.fileURL, .image, .url]

    /// The dropped image's bytes (the original file's when there is one), or nil if none of the items is an image.
    static func imageData(from providers: [NSItemProvider]) async -> Data? {
        for p in providers {
            if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
               let url = await loadURL(p, type: .fileURL), url.isFileURL, let d = readImageFile(url) { return d }
            if let type = p.registeredTypeIdentifiers.compactMap(UTType.init).first(where: { $0.conforms(to: .image) }),
               let d = await loadData(p, type: type), ArtImage.decode(d) != nil { return d }
            if p.canLoadObject(ofClass: PlatformImage.self), let image = await loadImage(p), let d = pngData(image) { return d }
        }
        return nil
    }

    /// The clipboard's image: a copied image file, or image data (PNG/TIFF/JPEG …).
    @MainActor
    static func imageData(from pasteboard: PlatformPasteboard) -> Data? {
        for u in pasteboard.fileURLs { if let d = readImageFile(u) { return d } }
        for type in pasteboard.typeIdentifiers {
            guard let ut = UTType(type), ut.conforms(to: .image) else { continue }
            for d in pasteboard.dataItems(for: ut) {
                if ut.conforms(to: .tiff), let png = pngData(PlatformImage(data: d)) { return png }
                if ArtImage.decode(d) != nil { return d }
            }
        }
        return nil
    }

    static func readImageFile(_ url: URL) -> Data? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let d = try? Data(contentsOf: url), ArtImage.decode(d) != nil else { return nil }
        return d
    }

    static func pngData(_ image: PlatformImage?) -> Data? {
        image?.pngRepresentation()
    }

    private static func loadURL(_ p: NSItemProvider, type: UTType) async -> URL? {
        await withCheckedContinuation { cont in
            _ = p.loadObject(ofClass: URL.self) { url, _ in cont.resume(returning: url) }
        }
    }

    private static func loadData(_ p: NSItemProvider, type: UTType) async -> Data? {
        await withCheckedContinuation { cont in
            _ = p.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in cont.resume(returning: data) }
        }
    }

    private static func loadImage(_ p: NSItemProvider) async -> PlatformImage? {
        await withCheckedContinuation { cont in
            _ = p.loadObject(ofClass: PlatformImage.self) { obj, _ in cont.resume(returning: obj as? PlatformImage) }
        }
    }
}
