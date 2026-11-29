//
//  ImportedListView.swift
//  CastSnip (iPad)
//
//  The start screen's Imported list: audio copied into the app (Open in… from Google Drive,
//  Share, the Files picker, drops). One file opens in the metadata editor; two files are a
//  multitrack edit's host tracks (in the order the names suggest, track A first).
//

import SwiftUI
import UniformTypeIdentifiers

struct ImportedListView: View {
    @Environment(\.openPodcast) private var openPodcast
    @Environment(Workspace.self) private var workspace
    @State private var store = ImportedFilesStore.shared
    @State private var selection = Set<URL>()
    @State private var isTargeted = false

    private var selected: [ImportedFile] { store.files.filter { selection.contains($0.url) } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Imported").font(.title2.bold())
                Spacer()
                Button { PlatformFilePicker.open(types: ImportedFilesStore.audioTypes, allowsMultiple: true, done: importAll) } label: {
                    Label("Import…", systemImage: "square.and.arrow.down")
                }
            }
            .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 8)

            if store.files.isEmpty {
                ContentUnavailableView {
                    Label("Nothing imported yet", systemImage: "tray")
                } description: {
                    Text("In Google Drive or Files, use Open in… or Share › CastSnip. Or tap Import… to pick files.")
                }
                .frame(maxHeight: .infinity)
            } else {
                List(store.files, selection: $selection) { f in
                    HStack {
                        Image(systemName: AudioFile.isMP3(f.url) ? "music.note" : "waveform")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.name).lineLimit(1).truncationMode(.middle)
                            Text("\(ByteCountFormatter.string(fromByteCount: f.size, countStyle: .file)) · \(f.added.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .contextMenu {
                        Button("Edit Metadata") { openPodcast(f.url) }
                        Button("Delete", role: .destructive) { store.remove(f); selection.remove(f.url) }
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { store.remove(f); selection.remove(f.url) }
                    }
                }
                .environment(\.editMode, .constant(.active))
            }

            if let error = store.lastError {
                Text(error).font(.caption).foregroundStyle(.red).padding(.horizontal, 20).padding(.bottom, 6)
            }
            actions
        }
        .onAppear { store.reload() }
        .onDrop(of: [.audio, .fileURL], isTargeted: $isTargeted) { providers in
            PadDrop.receiveAudio(providers) { url in importAll([url]) }
            return true
        }
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 3).padding(8)
            .opacity(isTargeted ? 0.7 : 0).allowsHitTesting(false))
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button {
                if let f = selected.first { openPodcast(f.url) }
            } label: { Label("Edit Metadata", systemImage: "square.and.pencil") }
                .buttonStyle(.borderedProminent)
                .fixedSize()
                .disabled(selected.count != 1)
            Button {
                let urls = Workspace.ordered(selected.map(\.url))
                workspace.openHostTracks(urls)
            } label: { Label("Edit Host Tracks", systemImage: "waveform.badge.plus") }
                .buttonStyle(.bordered)
                .fixedSize()
                .disabled(true)   // the multitrack editor arrives on iPad in a later build (Phase 2.6)
            Spacer(minLength: 8)
            Text(hint).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
        .labelStyle(.titleAndIcon)
        .lineLimit(1)
        .padding(16)
        .background(.bar)
    }

    private var hint: String {
        switch selected.count {
        case 0: "Select one file to edit its metadata."
        case 1: "Edit the metadata of \(selected[0].name)."
        case 2: "Host tracks: \(Workspace.ordered(selected.map(\.url)).map(\.lastPathComponent).joined(separator: " (A), ")) (B). Multitrack editing on iPad comes later."
        default: "Select one file, or two host tracks."
        }
    }

    private func importAll(_ urls: [URL]) {
        for u in urls {
            do { try store.importFile(u) } catch { store.lastError = error.localizedDescription }
        }
    }
}

/// Settings › Storage: what's imported and exported, and deleting it.
struct ImportedFilesSettingsView: View {
    @State private var store = ImportedFilesStore.shared
    @State private var exports: [URL] = []

    var body: some View {
        Form {
            Section {
                ForEach(store.files) { f in
                    LabeledContent(f.name, value: ByteCountFormatter.string(fromByteCount: f.size, countStyle: .file))
                }
                .onDelete { idx in for i in idx { store.remove(store.files[i]) } }
                if store.files.isEmpty { Text("None").foregroundStyle(.secondary) }
            } header: { Text("Imported") } footer: {
                Text("Copies of the audio you opened. Delete an episode's files once you've exported it; swipe to delete.")
            }
            Section {
                ForEach(exports, id: \.self) { u in Text(u.lastPathComponent) }
                    .onDelete { idx in
                        for i in idx { try? FileManager.default.removeItem(at: exports[i]) }
                        reloadExports()
                    }
                if exports.isEmpty { Text("None").foregroundStyle(.secondary) }
            } header: { Text("Exports") } footer: {
                Text("Also in Files › On My iPad › CastSnip › Exports.")
            }
        }
        .onAppear { store.reload(); reloadExports() }
    }

    private func reloadExports() {
        exports = ((try? FileManager.default.contentsOfDirectory(at: ExportsFolder.url, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles])) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

/// Audio dropped from Files or another app: the dropped file is a temporary copy that lives
/// only during the callback, so it is copied to a holding folder first, then imported.
enum PadDrop {
    static func receiveAudio(_ providers: [NSItemProvider], then open: @escaping @MainActor (URL) -> Void) {
        for p in providers {
            guard let type = ["public.mp3", "com.microsoft.waveform-audio", "public.aiff-audio", "public.mpeg-4-audio", "public.audio"]
                .first(where: { p.hasItemConformingToTypeIdentifier($0) }) else { continue }
            _ = p.loadFileRepresentation(forTypeIdentifier: type) { tmp, _ in
                guard let tmp else { return }
                let holding = FileManager.default.temporaryDirectory.appendingPathComponent("Dropped-\(UUID().uuidString)", isDirectory: true)
                let copy = holding.appendingPathComponent(p.suggestedName.map { $0 + "." + tmp.pathExtension } ?? tmp.lastPathComponent)
                do {
                    try FileManager.default.createDirectory(at: holding, withIntermediateDirectories: true)
                    try FileManager.default.copyItem(at: tmp, to: copy)
                } catch { return }
                Task { @MainActor in
                    open(copy)
                    try? FileManager.default.removeItem(at: holding)
                }
            }
        }
    }
}
