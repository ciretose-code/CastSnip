//
//  EditCuesSettingsView.swift
//  CastSnip
//
//  Settings → Auto Edit → Edit Cues: phrases a host says to ask for the last bit to be cut
//  ("let me start over"). The Content pass proposes a cut from the likely start of the
//  botched part through the cue. Optional: the list starts empty (the hosts don't use a
//  fixed phrase yet); the built-in examples can be added with one click.
//

import SwiftUI
import AutoEditKit

struct EditCuesSection: View {
    @Bindable var store: ContentPassStore

    init(store: ContentPassStore = .shared) { self.store = store }

    var body: some View {
        Section {
            ForEach(store.cuePhrases.indices, id: \.self) { i in
                HStack {
                    TextField("Phrase", text: Binding(get: { store.cuePhrases.indices.contains(i) ? store.cuePhrases[i] : "" },
                                                      set: { if store.cuePhrases.indices.contains(i) { store.cuePhrases[i] = $0 } }))
                    Button(role: .destructive) { store.remove(at: i) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Remove this phrase")
                }
                .labelsHidden()
            }
            HStack {
                Button { store.add() } label: { Label("Add Phrase", systemImage: "plus") }
                if !store.unusedExamples.isEmpty {
                    Menu("Add Example") {
                        ForEach(store.unusedExamples, id: \.self) { ex in Button(ex) { store.add(ex) } }
                    }
                    .fixedSize()
                }
            }
            Toggle("Look for edit cues in the Content pass", isOn: $store.editCues)
            if let error = store.lastError {
                Text(error).foregroundStyle(.red).font(.caption)
            }
        } header: { Text("Edit Cues") } footer: {
            Text("""
                Phrases you say on the recording to mark a redo, like "let me start over" or "scratch that". \
                The Content pass suggests cutting from where the botched part likely starts (the last long \
                pause, or a restart) through the phrase, for you to review. Empty until you add one; \
                examples: \(EditCueList.examples.prefix(4).joined(separator: ", ")), …
                """)
        }
    }
}
