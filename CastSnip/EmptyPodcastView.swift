//
//  EmptyPodcastView.swift
//  CastSnip
//

import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct EmptyPodcastView: View {
    @Environment(\.openPodcastPanel) private var openPodcastPanel
    @State private var isDraggingAudio = false
    /// The start screen's "Already have a finished mix?" box: one row, no centered hero.
    var compact = false

    var body: some View {
        Group {
            if compact { compactContent } else { fullContent }
        }
        .openAudioDrop(isTargeted: $isDraggingAudio)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.accentColor, lineWidth: 3)
                .padding(16)
                .opacity(isDraggingAudio ? 0.7 : 0)
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(EditorAccessibility.emptyEditor)
        .accessibilityLabel(EmptyEditorCopy.title)
        .accessibilityHint(EmptyEditorCopy.detail)
    }

    private var fullContent: some View {
        VStack(spacing: 16) {
            Image(systemName: "square.and.arrow.down")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(EmptyEditorCopy.title)
                .font(.title2)
            Text(EmptyEditorCopy.detail)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button("Open...") {
                openPodcastPanel()
            }
            .keyboardShortcut("o")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }

    private var compactContent: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.and.arrow.down")
                .font(.title2)
                .foregroundStyle(Color.finishLine)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(WorkflowCopy.skipHeading).font(.headline)
                Text(WorkflowCopy.skipDetail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Open...") {
                openPodcastPanel()
            }
            .keyboardShortcut("o")
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Dropping one audio file opens it in the metadata editor. Shared by the empty-editor view
/// and the start screen's Finish card.
struct OpenAudioDrop: ViewModifier {
    @Environment(\.openPodcast) private var openPodcast
    @Environment(AudioFile.self) private var podcastAudioFile
    @Binding var isTargeted: Bool

    func body(content: Content) -> some View {
        content.onDrop(of: [.mp3, .wav, .aiff, .mpeg4Audio, .audio], isTargeted: $isTargeted) { providers in
            handleAudioDrop(providers: providers)
        }
    }

    private func handleAudioDrop(providers: [NSItemProvider]) -> Bool {
        #if os(iOS)
        PadDrop.receiveAudio(Array(providers.prefix(1)), into: .shared) { url in
            openPodcast(url)
        } failed: {
            podcastAudioFile.errorMessage = $0
        }
        return !providers.isEmpty
        #else
        guard let provider = providers.first else { return false }
        let types = ["public.mp3", "public.wav", "public.aiff-audio", "public.mpeg-4-audio", "public.audio"]
        guard let type = types.first(where: { provider.hasItemConformingToTypeIdentifier($0) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: type, options: nil) { item, _ in
            if let url = item as? URL {
                DispatchQueue.main.async {
                    openPodcast(url)
                }
            }
        }
        return true
        #endif
    }
}

extension View {
    func openAudioDrop(isTargeted: Binding<Bool>) -> some View {
        modifier(OpenAudioDrop(isTargeted: isTargeted))
    }
}
