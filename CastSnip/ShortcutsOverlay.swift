//
//  ShortcutsOverlay.swift
//  CastSnip
//
//  ⌘K in the multitrack editor: a frosted card over the editor listing every key.
//

import SwiftUI

/// The multitrack editor's keys, grouped for the ⌘K card. A row that names a `check` is also
/// verified against `EditorKeyMap` in tests, so the card cannot drift from what the keys do.
enum ShortcutCatalog {
    struct Row: Identifiable, Equatable {
        var label: String
        /// Key caps shown for the row (one per alternative).
        var keys: [String]
        /// A stroke and the action the editor should run for it.
        var check: (stroke: EditorKeyStroke, action: EditorKeyAction)?
        var id: String { label }
        static func == (a: Row, b: Row) -> Bool { a.label == b.label && a.keys == b.keys }
    }
    struct Group: Identifiable, Equatable {
        var title: String
        var rows: [Row]
        var id: String { title }
    }

    /// A plain character key.
    private static func ch(_ c: String, _ a: EditorKeyAction, shift: Bool = false, base: String? = nil) -> (EditorKeyStroke, EditorKeyAction) {
        (EditorKeyStroke(key: nil, characters: c, charactersIgnoringModifiers: base ?? c, shift: shift), a)
    }
    private static func pos(_ k: EditorKeyStroke.Key, _ a: EditorKeyAction) -> (EditorKeyStroke, EditorKeyAction) {
        (EditorKeyStroke(key: k), a)
    }
    private static func cmd(_ c: String, _ a: EditorKeyAction) -> (EditorKeyStroke, EditorKeyAction) {
        (EditorKeyStroke(key: nil, characters: c, charactersIgnoringModifiers: c, command: true), a)
    }

    static let groups: [Group] = [
        Group(title: "Playback", rows: [
            Row(label: "Play / pause", keys: ["Space"], check: pos(.space, .togglePlay)),
            Row(label: "Play selection", keys: ["P"], check: ch("p", .playSelected)),
            Row(label: "Play original", keys: ["O"], check: ch("o", .playOriginal)),
            Row(label: "Previous edit", keys: ["K", "↑"], check: ch("k", .stepEdit(-1))),
            Row(label: "Next edit", keys: ["J", "↓"], check: ch("j", .stepEdit(1))),
        ]),
        Group(title: "Mark & cut", rows: [
            Row(label: "Mark section start", keys: ["["], check: ch("[", .markSectionStart)),
            Row(label: "Mark section end", keys: ["]"], check: ch("]", .markSectionEnd)),
            Row(label: "Cut from both tracks", keys: ["X"], check: ch("x", .cut)),
            Row(label: "Mute selection", keys: ["M"], check: ch("m", .mute)),
            Row(label: "Mark as filler", keys: ["F"], check: ch("f", .markFiller)),
            Row(label: "Insert room", keys: ["G"], check: ch("g", .insertRoom)),
            Row(label: "Untangle", keys: ["U"], check: ch("u", .untangle)),
        ]),
        Group(title: "Review edits", rows: [
            Row(label: "Yes, it's a filler", keys: ["Y"], check: ch("y", .judge(isFiller: true))),
            Row(label: "No, keep it", keys: ["N"], check: ch("n", .judge(isFiller: false))),
            Row(label: "Enable / skip edit", keys: ["↩"], check: pos(.return, .toggleSelectedEdit)),
            Row(label: "Delete selected", keys: ["⌫"], check: pos(.delete, .deleteSelected)),
            Row(label: "Reveal selected", keys: ["Z"], check: ch("z", .revealSelected)),
            Row(label: "Restore tightened pause", keys: ["R"], check: ch("r", .restoreTightenCut)),
            Row(label: "Undo / redo", keys: ["⌘Z", "⇧⌘Z"], check: nil),
        ]),
        Group(title: "View", rows: [
            Row(label: "Zoom in", keys: ["=", "⌘="], check: ch("=", .zoom(2))),
            Row(label: "Zoom out", keys: ["-", "⌘-"], check: ch("-", .zoom(0.5))),
            Row(label: "Zoom to fit", keys: ["⌘0"], check: cmd("0", .zoomToFit)),
            Row(label: "Pan", keys: ["←", "→"], check: pos(.left, .pan(-0.25))),
            Row(label: "Tightened pauses", keys: ["T"], check: ch("t", .toggleShowTightened)),
            Row(label: "Show / hide mutes", keys: ["H"], check: ch("h", .toggleShowMutes)),
            Row(label: "Edit list", keys: ["⌥⌘I"], check: nil),
            Row(label: "This shortcuts card", keys: ["⌘K"], check: cmd("k", .toggleShortcuts)),
        ]),
        Group(title: "Edit type", rows: [
            Row(label: "Filler", keys: ["⌥F"], check: nil),
            Row(label: "Noise", keys: ["⌥N"], check: nil),
            Row(label: "Cough / sneeze", keys: ["⌥C"], check: nil),
            Row(label: "Pop", keys: ["⌥P"], check: nil),
            Row(label: "Other", keys: ["⌥M"], check: nil),
        ]),
        Group(title: "Tracks", rows: [
            Row(label: "Mute track A / B", keys: ["1", "2"], check: ch("1", .toggleMute(track: 0))),
            Row(label: "Solo track A / B", keys: ["⇧1", "⇧2"], check: ch("!", .toggleSolo(track: 0), shift: true, base: "1")),
        ]),
        Group(title: "Chapters", rows: [
            Row(label: "Add at playhead", keys: ["⌘N"], check: cmd("n", .addChapter)),
            Row(label: "Accept suggested", keys: ["⌘↩"], check: nil),
            Row(label: "Reject suggested", keys: ["⌥⌘⌫"], check: nil),
            Row(label: "Nudge 0.5 s", keys: ["⌥⌘←", "⌥⌘→"], check: nil),
            Row(label: "Previous / next chapter", keys: ["⌘[", "⌘]"], check: nil),
            Row(label: "Previous / next, then play", keys: ["⌥⌘[", "⌥⌘]"], check: nil),
            Row(label: "Episode notes", keys: ["⌥⌘A"], check: nil),
        ]),
    ]

    /// The groups with only the rows matching `query` (label or key cap), dropping empty groups.
    static func filtered(_ query: String, in groups: [Group] = ShortcutCatalog.groups) -> [Group] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return groups }
        return groups.compactMap { g in
            let rows = g.rows.filter { r in
                r.label.lowercased().contains(q) || g.title.lowercased().contains(q)
                    || r.keys.contains { $0.lowercased() == q || $0.lowercased().contains(q) }
            }
            return rows.isEmpty ? nil : Group(title: g.title, rows: rows)
        }
    }
}

/// The frosted card over a lightly dimmed editor. Click outside it, Esc or ⌘K closes it.
struct ShortcutsOverlayCard: View {
    let dismiss: () -> Void
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        let groups = ShortcutCatalog.filtered(query)
        ZStack {
            Color.black.opacity(0.18)
                .contentShape(Rectangle())
                .onTapGesture(perform: dismiss)
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Text("Keyboard shortcuts").font(.title3.weight(.semibold))
                    Spacer()
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Filter shortcuts", text: $query)
                            .textFieldStyle(.plain)
                            .focused($searchFocused)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .frame(maxWidth: 260)
                    .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 8))
                }
                if groups.isEmpty {
                    Text("No shortcuts match “\(query)”")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 120)
                } else {
                    ScrollView {
                        columns(groups)
                            .padding(.trailing, 18)   // keep the scroller off the text
                    }
                }
                Divider()
                HStack(spacing: 18) {
                    Label("esc to close", systemImage: "escape")
                    Text("Type to filter")
                    Spacer()
                    Text("Help ▸ Keyboard Shortcuts lists the menu commands too")
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .padding(26)
            .frame(maxWidth: 1000, maxHeight: 640)
            .background(.ultraThinMaterial.opacity(0.75), in: .rect(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.14)))
            .shadow(color: .black.opacity(0.35), radius: 28, y: 12)
            .padding(30)
        }
        .onAppear { searchFocused = true }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Keyboard shortcuts")
    }

    /// Three columns, balanced by row count so the card stays short.
    private func columns(_ groups: [ShortcutCatalog.Group]) -> some View {
        let cols = Self.split(groups, into: 3)
        return HStack(alignment: .top, spacing: 32) {
            ForEach(cols.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(cols[i]) { g in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(g.title.uppercased())
                                .font(.caption.weight(.bold)).tracking(1)
                                .foregroundStyle(Color.accentColor)
                            ForEach(g.rows) { r in
                                HStack(spacing: 8) {
                                    Text(r.label)
                                    Spacer(minLength: 8)
                                    ForEach(r.keys, id: \.self) { KeyCap(text: $0) }
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }

    /// Fill `count` columns in order, starting the next one when this one holds its share of rows.
    static func split(_ groups: [ShortcutCatalog.Group], into count: Int) -> [[ShortcutCatalog.Group]] {
        let total = groups.reduce(0) { $0 + $1.rows.count + 2 }
        let share = Double(total) / Double(max(1, count))
        var out: [[ShortcutCatalog.Group]] = [[]]
        var used = 0.0
        for g in groups {
            let weight = Double(g.rows.count + 2)
            if used > 0, used + weight / 2 > share, out.count < count { out.append([]); used = 0 }
            out[out.count - 1].append(g)
            used += weight
        }
        return out
    }
}

private struct KeyCap: View {
    let text: String
    /// A raised keyboard key: a lit top face over a darker base that shows as a thick lower edge.
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        Text(text)
            .font(.system(.callout, design: .rounded).weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 7).padding(.top, 2).padding(.bottom, 3)
            .frame(minWidth: 26, minHeight: 24)
            .background(
                shape.fill(LinearGradient(colors: [.white.opacity(0.30), .white.opacity(0.10)], startPoint: .top, endPoint: .bottom))
            )
            .overlay(shape.strokeBorder(.white.opacity(0.35), lineWidth: 0.75))
            .background(
                shape.fill(.black.opacity(0.45)).offset(y: 2.5)      // the key's side, below the face
            )
            .shadow(color: .black.opacity(0.25), radius: 1.5, y: 2)
            .padding(.bottom, 2.5)
    }
}
