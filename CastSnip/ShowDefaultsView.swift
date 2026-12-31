//
//  ShowDefaultsView.swift
//  CastSnip
//
//  Settings → Show.
//

import SwiftUI
import Observation
import UniformTypeIdentifiers

struct ShowDefaultsView: View {
    @Bindable var store: ShowDefaultsStore
    @State private var isDropTarget = false
    @State private var artwork = ArtworkActions()
    @State private var feedURLDraft = FeedURLDraft()
    @FocusState private var feedURLFocused: Bool

    init(store: ShowDefaultsStore = .shared) { self.store = store }

    var body: some View {
        Form {
            Section {
                TextField("Show name", text: $store.showName)
                TextField("Authors", text: $store.authors)
            } footer: {
                Text("Filled in when you open one of this show's episodes and the field is empty.")
            }
            Section {
                LabeledContent("Episode artwork") {
                    HStack(alignment: .top, spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12))
                            if let image = store.artwork {
                                Image(platformImage: image).resizable().scaledToFit()
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            } else {
                                Image(systemName: "photo").font(.title).foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 96, height: 96)
                        .overlay(RoundedRectangle(cornerRadius: 6)
                            .stroke(isDropTarget ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: isDropTarget ? 2 : 1))
                        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTarget) { providers in drop(providers) }
                        .accessibilityLabel(store.artwork == nil ? "No show artwork" : "Show artwork")
                        VStack(alignment: .leading, spacing: 6) {
                            Button("Choose…") { choose() }
                            #if os(iOS)
                            Button("Paste Image") { artwork.paste(in: store) }
                            #endif
                            Button("Clear") {
                                artwork.clear(in: store)
                            }
                            .disabled(store.artwork == nil)
                        }
                        #if os(iOS)
                        // Without a style of their own, buttons in one Form row can all fire from a single tap.
                        .buttonStyle(.bordered)
                        #endif
                    }
                }
                if let artworkMessage = artwork.message {
                    Text(artworkMessage).foregroundStyle(.red).font(.caption)
                }
            } footer: {
                Text("Used as the cover image of this show's episodes that have none (drop an image or choose a file).")
            }
            Section {
                Picker("Bitrate", selection: $store.encodeFormat.bitrate) {
                    ForEach(EncodeBitrate.allCases) { Text($0.menuTitle).tag($0) }
                }
                Picker("Channels", selection: $store.encodeFormat.channels) {
                    ForEach(EncodeChannels.allCases) { Text($0.menuTitle).tag($0) }
                }
                Picker("Sample rate", selection: $store.encodeFormat.sampleRate) {
                    ForEach(EncodeSampleRate.allCases) { Text($0.menuTitle).tag($0) }
                }
                LabeledContent("Size") {
                    Text(String(format: "about %.2f MB per minute", Double(store.encodeFormat.bitrate.rawValue) * 60 / 8 / 1000))
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("MP3 format")
            } footer: {
                Text("Encode to MP3 starts with this format for this show's episodes. The published episodes are 96 kbps, mono, 44.1 kHz (about 22 MB for 30 minutes).")
            }
            Section {
                TextField("File prefix", text: $store.filePrefix)
                LabeledContent("Example") {
                    Text("\(store.trimmedPrefix.isEmpty ? "host_episode_468-mix" : store.trimmedPrefix + "468").mp3")
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("The mix is named from this prefix and the episode number in the original tracks' names. Files named like this are recognised as this show's episodes, and the episode number comes from the name.")
            }
            Section {
                let feedURL = Binding(get: { feedURLDraft.displayedText(in: store) },
                                      set: { feedURLDraft.text = $0 })
                TextField("Feed URL", text: feedURL, prompt: Text("https://example.com/feed.xml"))
                    .focused($feedURLFocused)
                    .onSubmit(commitFeedURL)
                    .onChange(of: feedURLFocused) { _, focused in
                        if !focused { commitFeedURL() }
                    }
                    .onDisappear(perform: commitFeedURL)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
            } footer: {
                Text("The show's RSS feed (optional). When set, the Episode tab finds the published episode in it by episode number, to copy its link.")
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private func choose() {
        #if os(iOS)
        FilePickerCenter.shared.present(artwork.artworkRequest(for: store))
        #else
        artwork.choose(in: store) {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image]
            panel.allowsMultipleSelection = false
            return panel.runModal() == .OK ? panel.url : nil
        }
        #endif
    }

    /// Runs artwork actions and keeps their message for this Settings view. The store tracks the latest
    /// action, because a provider may finish loading after Settings was closed and opened again.
    @MainActor
    @Observable
    final class ArtworkActions {
        private(set) var message: String?

        func begin(in store: ShowDefaultsStore) -> UUID {
            store.artworkOperation = UUID()
            message = nil
            return store.artworkOperation
        }

        func complete(_ id: UUID, in store: ShowDefaultsStore, update: () -> String?) {
            guard store.artworkOperation == id else { return }
            message = update()
        }

        #if os(macOS)
        /// Cancelling the open panel leaves an image that is still loading alone.
        func choose(in store: ShowDefaultsStore, from pick: () -> URL?) {
            guard let url = pick() else { return }
            complete(begin(in: store), in: store) { store.useArtwork(from: url) }
        }
        #endif

        func paste(in store: ShowDefaultsStore, from pasteboard: PlatformPasteboard = .general) {
            complete(begin(in: store), in: store) { store.pasteArtwork(from: pasteboard) }
        }

        func clear(in store: ShowDefaultsStore) {
            _ = begin(in: store)
            store.clearArtwork()
        }

        func artworkRequest(for store: ShowDefaultsStore) -> FilePickerRequest {
            let id = begin(in: store)
            return FilePickerRequest(types: [.image], done: { urls in
                self.complete(id, in: store) { store.useArtwork(from: urls.first) }
            }, failed: {
                self.complete(id, in: store) { ShowDefaultsStore.unusableArtworkMessage }
            })
        }
    }

    private func commitFeedURL() {
        feedURLDraft.commit(to: store)
    }

    /// The Feed URL as typed. The store, which the Episode tab reads, changes only on commit.
    struct FeedURLDraft {
        /// Nil displays the saved address. An empty string is an edit until committed.
        var text: String?

        func displayedText(in store: ShowDefaultsStore) -> String {
            text ?? store.feedURL
        }

        mutating func commit(to store: ShowDefaultsStore) {
            guard let text else { return }
            if store.feedURL != text { store.feedURL = text }
            self.text = nil
        }
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        let actions = artwork
        let id = actions.begin(in: store)
        if provider.canLoadObject(ofClass: URL.self) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                Task { @MainActor in actions.complete(id, in: store) { store.useArtwork(from: url) } }
            }
            return true
        }
        if provider.canLoadObject(ofClass: PlatformImage.self) {
            _ = provider.loadObject(ofClass: PlatformImage.self) { image, _ in
                let image = image as? PlatformImage
                Task { @MainActor in actions.complete(id, in: store) { store.useArtwork(image: image) } }
            }
            return true
        }
        actions.complete(id, in: store) { ShowDefaultsStore.unusableArtworkMessage }
        return false
    }
}
