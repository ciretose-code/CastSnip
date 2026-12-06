//
//  AutoEditSettingsView.swift
//  CastSnip
//
//  Settings → Auto Edit: the filler model in use and the editing passes.
//

import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct AutoEditSettingsView: View {
    @Bindable var store: AutoEditSettingsStore
    @Bindable var models: AutoEditModelStore

    init(store: AutoEditSettingsStore = .shared, models: AutoEditModelStore = .shared) {
        self.store = store
        self.models = models
    }

    var body: some View {
        Form {
            Section {
                LabeledContent(models.isBuiltIn ? "Built in" : "Installed") {
                    Text(models.current.map { "\($0.modelID)\($0.freezeID.map { " (\($0))" } ?? "")" } ?? "None")
                        .foregroundStyle(models.current == nil ? .secondary : .primary)
                }
                #if os(macOS)
                Button("Install Model…") { installModel() }
                if !models.isBuiltIn, models.current != nil {
                    Button("Use Built-in Model") { models.useBuiltIn() }
                }
                #else
                Text("iPad uses the model that ships in the app.").font(.caption).foregroundStyle(.secondary)
                #endif
                if let error = models.lastError {
                    Text(error).foregroundStyle(.red).font(.caption)
                }
            } header: { Text("Model") } footer: {
                Text("Finds fillers (um, uh). The built-in model was trained on one show's two hosts and is untested on other voices.")
            }
            Section {
                number("Track A threshold", $store.settings.silenceThresholdDB[0], "dB", 1)
                number("Track B threshold", $store.settings.silenceThresholdDB[1], "dB", 1)
                number("Minimum silence", $store.settings.minimumSilenceSeconds, "s", 2)
                number("Fade", $store.settings.silenceFadeSeconds, "s", 2)
            } header: { Text("Remove Silence") } footer: {
                Text("Mutes each track where it stays below its threshold. −43 dB matches Ferrite's 2% strip-silence threshold.")
            }
            Section {
                number("Pauses longer than", $store.settings.minimumPauseSeconds, "s", 2)
                number("Shorten to", $store.settings.keptPauseSeconds, "s", 2)
                number("Quiet below", $store.settings.tightenThresholdDB, "dB", 0)
                number("Crossfade", $store.settings.seamFadeSeconds, "s", 2)
                Toggle("Tighten on export", isOn: $store.tightenOnExport)
            } header: { Text("Tighten") } footer: {
                Text("Removes time only where both hosts are quiet. Runs on the current silence and filler edits. Tighten on export: Mix & Finish and Export Tracks tighten the final edit once more; off, they export exactly what the editor plays.")
            }
            Section {
                Toggle("Level tracks", isOn: $store.settings.levelTracks)
                number("Target level", $store.settings.levelTargetDB, "dB", 0)
                number("Maximum boost", $store.settings.levelMaxBoostDB, "dB", 0)
            } header: { Text("Levels") } footer: {
                Text("Brings each host's speech to the target loudness for playback and export. Silences are ignored when measuring. Click the dB under a track's mic in the editor to add gain after leveling and its −1 dB peak ceiling. With Level tracks off, only your gain applies.")
            }
            FlaggedWordsSection()
            EditCuesSection()
            Section("Review") {
                number("Play around each edit", $store.auditionSeconds, "s", 1)
                Toggle("Play the edit when jumping to it", isOn: $store.autoPlayOnJump)
            }
            Button("Restore Defaults") { store.reset() }
        }
        .formStyle(.grouped)
        .frame(minWidth: 380, idealWidth: 440)
        .padding()
    }

    private func number(_ label: String, _ value: Binding<Double>, _ unit: String, _ digits: Int) -> some View {
        LabeledContent(label) {
            TextField(unit, value: value, format: .number.precision(.fractionLength(digits)))
                .multilineTextAlignment(.trailing)
                .frame(width: 64)
            Text(unit).foregroundStyle(.secondary)
        }
    }

    #if os(macOS)
    private func installModel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.treatsFilePackagesAsDirectories = true
        panel.prompt = "Install"
        panel.title = "Choose a .autoeditmodel folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try models.install(from: url)
            models.lastError = nil
        } catch {
            models.lastError = "Could not install model: \(error.localizedDescription)"
        }
    }
#endif
}
