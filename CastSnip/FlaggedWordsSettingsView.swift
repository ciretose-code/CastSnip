//
//  FlaggedWordsSettingsView.swift
//  CastSnip
//
//  Settings → Auto Edit → Flagged Words: words the hosts never say on the show (family
//  names). The editor flags each one it finds in the transcript for review; a flag never
//  mutes anything by itself.
//

import SwiftUI
import AutoEditKit

struct FlaggedWordsSection: View {
    @Bindable var store: FlaggedWordsStore

    init(store: FlaggedWordsStore = .shared) { self.store = store }

    var body: some View {
        Section {
            ForEach($store.terms) { $term in
                HStack(alignment: .firstTextBaseline) {
                    TextField("Word or name", text: $term.term)
                        .frame(minWidth: 100)
                    TextField("Other spellings, comma-separated", text: $term.variantsText)
                        .foregroundStyle(.secondary)
                    Button(role: .destructive) { store.remove(term.id) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Remove this word")
                }
                .labelsHidden()
            }
            Button { store.add() } label: { Label("Add Word", systemImage: "plus") }
            Toggle("Also flag common swear words", isOn: $store.flagsSwearWords)
                .help("Flags common English swear words and slurs (with endings like -ing and compounds like -head) from a built-in list. Exact words only.")
            if let error = store.lastError {
                Text(error).foregroundStyle(.red).font(.caption)
            }
        } header: { Text("Flagged Words") } footer: {
            Text("""
                Words that should never be on the show, like family names. The editor flags each one it \
                finds in the transcript for you to review (Flagged Words in the toolbar); nothing is muted \
                unless you apply it. Add other spellings the transcriber might use. A term can be several \
                words. This list stays on this Mac and isn't shared: it is not saved in edits, review \
                labels or exports.
                """)
        }
    }
}
