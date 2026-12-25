//
//  ShowDefaultsView.swift
//  CastSnip
//
//  Settings → Show.
//

import SwiftUI
import UniformTypeIdentifiers

struct ShowDefaultsView: View {
    @Bindable var store: ShowDefaultsStore
    @Bindable private var encode = EncodeBitrateStore.shared
    @State private var isDropTarget = false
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
                            Button("Clear") { store.clearArtwork() }.disabled(store.artwork == nil)
                        }
                    }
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
                Picker("Target", selection: $encode.loudnessTarget) {
                    ForEach(EncodeLoudness.allCases) { Text($0.menuTitle).tag($0) }
                }
            } header: {
                Text("Loudness")
            } footer: {
                Text("Used for any episode when Normalize loudness is on in Encode to MP3. Peaks are held at -1 dBTP.")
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
        PlatformFilePicker.open(types: [.image]) { urls in
            if let url = urls.first { try? store.setArtwork(from: url) }
        }
        #else
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? store.setArtwork(from: url)
        #endif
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
        if provider.canLoadObject(ofClass: URL.self) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in try? store.setArtwork(from: url) }
            }
            return true
        }
        if provider.canLoadObject(ofClass: PlatformImage.self) {
            _ = provider.loadObject(ofClass: PlatformImage.self) { image, _ in
                guard let image = image as? PlatformImage else { return }
                Task { @MainActor in try? store.setArtwork(image) }
            }
            return true
        }
        return false
    }
}
