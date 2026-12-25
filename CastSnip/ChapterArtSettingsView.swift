//
//  ChapterArtSettingsView.swift
//  CastSnip
//
//  Settings → Chapter Art: which image model the Generate button uses, and its API key
//  (kept in the login Keychain, never in files or logs). Each provider has a "Get a key…" link,
//  a line on what the account needs, Test Key (one cheap read of the chosen model), and Paste,
//  which recognizes whose key is on the clipboard, saves it and tests it.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AutoEditChapterArt
import SwiftUI

struct ChapterArtSettingsView: View {
    var model: ChapterArtModel = .shared
    @State private var playgroundPromptDraft = PlaygroundPromptDraft()
    @FocusState private var playgroundPromptFocused: Bool
    @State private var keys: [ArtProvider: String] = [:]
    @State private var saved: [ArtProvider: String] = [:]
    @State private var pasteNote: String?
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            Section {
                Picker("Generate with", selection: Binding(get: { model.source }, set: { model.source = $0 })) {
                    ForEach(ChapterArtModel.Source.all) { Text($0.displayName).tag($0) }
                }
                if model.source == .imagePlayground {
                    Picker("Image Playground style", selection: Binding(get: { model.playgroundStyleID }, set: { model.playgroundStyleID = $0 })) {
                        ForEach(ChapterArtModel.playgroundStyles, id: \.id) { Text($0.name).tag($0.id) }
                    }
                    let prompt = Binding(get: { playgroundPromptDraft.displayedText(in: model) },
                                         set: { playgroundPromptDraft.text = $0 })
                    let isDefault = prompt.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines) == ArtPrompt.housePlaygroundPrompt
                    TextField("Image Playground prompt", text: prompt)
                        .focused($playgroundPromptFocused)
                        .onSubmit(commitPlaygroundPrompt)
                        .onChange(of: playgroundPromptFocused) { _, focused in
                            if !focused { commitPlaygroundPrompt() }
                        }
                        .onDisappear(perform: commitPlaygroundPrompt)
                    HStack {
                        Text((isDefault ? "The house style's short form." : "Custom prompt.")
                             + " Added after the chapter's title and topic; up to 160 characters.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Reset to Default") {
                            model.resetPlaygroundPrompt()
                            playgroundPromptDraft.text = nil
                        }
                        .disabled(isDefault && model.isHousePlaygroundPrompt)
                    }
                    if let blocker = model.generateBlocker {
                        Label(blocker,
                              systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                    }
                } else {
                    Picker("Model", selection: Binding(get: { model.model(for: model.provider) }, set: { model.setModel($0, for: model.provider) })) {
                        ForEach(ChapterArtModel.models(model.provider), id: \.self) { Text($0).tag($0) }
                    }
                }
                HStack {
                    Button("Paste Key from Clipboard") { paste() }
                        .help("Recognizes a Gemini (AIza…) or OpenAI (sk-…) key on the clipboard, saves it in the Keychain and tests it")
                    if let pasteNote { Text(pasteNote).font(.caption).foregroundStyle(.secondary) }
                }
            } footer: {
                Text(Self.sourceFooter)
            }
            Section {
                TextEditor(text: Binding(get: { model.styleText }, set: { model.styleText = $0 }))
                    .font(.callout)
                    .frame(minHeight: 110)
                HStack {
                    Text(model.isHouseStyle ? "The Mostly Security house style, from the show logo." : "Custom style.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset to House Style") { model.resetStyle() }.disabled(model.isHouseStyle)
                }
            } header: {
                Text("Style")
            } footer: {
                Text(Self.styleFooter)
            }
            ForEach(ArtProvider.allCases, id: \.self) { p in
                Section {
                    HStack {
                        SecureField(model.hasKey(p) ? "Key saved in the Keychain" : "API key", text: Binding(get: { keys[p] ?? "" }, set: { keys[p] = $0 }))
                        Button("Save") {
                            let k = keys[p] ?? ""
                            saved[p] = model.saveKey(k, for: p) ? "Saved \(ArtAPIKeys.masked(k))" : "Couldn't save to the Keychain"
                            keys[p] = ""
                            Task { await model.testKey(p, key: k) }
                        }
                        .disabled((keys[p] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
                        Button("Remove", role: .destructive) {
                            model.saveKey("", for: p)
                            saved[p] = "Removed"
                        }
                        .disabled(!model.hasKey(p))
                    }
                    HStack(spacing: 12) {
                        Button("Get a key…") { openURL(p.keyPageURL) }
                            .help(p.keyPageURL.absoluteString)
                        Button("Billing…") { openURL(p.billingURL) }
                            .help(p.billingURL.absoluteString)
                        if let v = p.verificationURL {
                            Button("Verify Organization…") { openURL(v) }.help(v.absoluteString)
                        }
                        Spacer()
                        if model.checkingKeys.contains(p) { ProgressView().controlSize(.small) }
                        Button("Test Key") { Task { await model.testKey(p, key: keys[p]) } }
                            .disabled(model.checkingKeys.contains(p) || (!model.hasKey(p) && (keys[p] ?? "").isEmpty))
                            .help("One read of \(model.model(for: p)) with this key: proves the key works without making an image")
                    }
                    .linkButtonStyle()
                    if let check = model.keyChecks[p] {
                        Label(check.message, systemImage: check.isOK ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(check.isOK ? Color.green : Color.orange)
                            .help(check.detail ?? "")
                    } else if let s = saved[p] {
                        Text(s).font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text(p.displayName)
                } footer: {
                    Text(p.keyRequirements)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private static let sourceFooter = "Article images are found without a key. Image Playground runs on this \(DeviceName.short) for free: Generate (✨) opens it with the chapter's subject and the Image Playground prompt, and the image you keep joins the strip. Gemini and OpenAI need an API key; each image is one paid request."
    private static let styleFooter = "Used for every chapter so the art looks like one set: Generate with Gemini or OpenAI and Copy Prompt both include it. Image Playground can't take a long prompt, so it uses the Image Playground prompt above instead."

    private func commitPlaygroundPrompt() {
        playgroundPromptDraft.commit(to: model)
    }

    @MainActor
    struct PlaygroundPromptDraft {
        /// Nil displays the saved prompt. An empty string is an edit until committed.
        var text: String?

        func displayedText(in model: ChapterArtModel) -> String {
            text ?? model.playgroundPromptText
        }

        mutating func commit(to model: ChapterArtModel) {
            guard let text else { return }
            model.playgroundPromptText = text
            self.text = nil
        }
    }

    private func paste() {
        let text = PlatformPasteboard.general.string
        Task {
            switch await model.pasteKey(text) {
            case .saved(let p, let masked): pasteNote = "Saved \(p == .gemini ? "Gemini" : "OpenAI") key \(masked)"
            case .unrecognized: pasteNote = "The clipboard doesn't hold a Gemini (AIza…) or OpenAI (sk-…) key."
            case .empty: pasteNote = "The clipboard is empty."
            case .keychainFailed(let p): pasteNote = "Couldn't save the \(p.displayName) key to the Keychain."
            }
        }
    }
}
