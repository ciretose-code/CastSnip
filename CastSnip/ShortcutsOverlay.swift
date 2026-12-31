//
//  ShortcutsOverlay.swift
//  CastSnip
//
//  ⌘K in the multitrack editor: a frosted card over the editor listing every key.
//

import SwiftUI

/// The multitrack editor's keys, grouped for the ⌘K card and the Help window. A row that names a
/// `check` is also verified against `EditorKeyMap` in tests, so neither can drift from what the keys do.
enum ShortcutCatalog {
    struct Row: Identifiable, Equatable {
        var label: String
        /// Key caps shown for the row (one per alternative).
        var keys: [String]
        /// A stroke and the action the editor should run for it.
        var check: (stroke: EditorKeyStroke, action: EditorKeyAction)?
        /// A key only a menu command owns (the editor's key map never sees it), so there is nothing to check.
        var menuOnly = false
        /// Key caps in multitrack Help: nil uses the card's keys, empty marks a single-track-only row.
        var multitrackHelpKeys: [String]? = nil
        /// What the key does, in plain words (shown when the pointer is over the row).
        var detail: String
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
    private static func opt(_ c: String, _ a: EditorKeyAction) -> (EditorKeyStroke, EditorKeyAction) {
        (EditorKeyStroke(key: nil, characters: c, charactersIgnoringModifiers: c, option: true), a)
    }
    private static func cmd(_ c: String, _ a: EditorKeyAction) -> (EditorKeyStroke, EditorKeyAction) {
        (EditorKeyStroke(key: nil, characters: c, charactersIgnoringModifiers: c, command: true), a)
    }

    static let groups: [Group] = [
        Group(title: "Playback", rows: [
            Row(label: "Play / pause", keys: ["Space"], check: pos(.space, .togglePlay),
                detail: "Starts or stops playback from the playhead. It works from anywhere in the editor, except while you are typing in a text field."),
            Row(label: "Play selection", keys: ["P"], check: ch("p", .playSelected),
                detail: "Plays the selected edit with a few seconds before and after it, the way it would sound applied, even if you have not applied it. Listening does not apply it, and other edits play as your current plan has them. If an applied long edit already covers it, you hear the original audio. For a long cut it plays across the cut so you hear the join."),
            Row(label: "Play original", keys: ["O"], check: ch("o", .playOriginal),
                detail: "Like Play selection, but plays the untouched recording. For a cut, that is the audio being removed, so you can judge whether the edit is right."),
            Row(label: "Previous edit", keys: ["K", "↑"], check: ch("k", .stepEdit(-1)),
                detail: "Moves the selection to the previous edit in the list. The view follows it. The up arrow does the same."),
            Row(label: "Next edit", keys: ["J", "↓"], check: ch("j", .stepEdit(1)),
                detail: "Moves the selection to the next edit in the list. The view follows it. The down arrow does the same."),
        ]),
        Group(title: "Mark & cut", rows: [
            Row(label: "Mark section start", keys: ["["], check: ch("[", .markSectionStart),
                detail: "While the audio plays, press [ at the moment a part you want to remove begins. A dashed line marks the spot until you press ] at the end."),
            Row(label: "Mark section end", keys: ["]"], check: ch("]", .markSectionEnd),
                detail: "Press ] where the section ends. Everything between [ and ] is selected on both tracks, ready to cut with X or mute with M."),
            Row(label: "Cut from both tracks", keys: ["X"], check: ch("x", .cut),
                detail: "Removes the selected range from both tracks and closes the gap, so the episode gets shorter. With a mute selected instead, it turns that mute into a cut. Cuts show as gray with diagonal stripes."),
            Row(label: "Mute selection", keys: ["M"], check: ch("m", .mute),
                detail: "Silences the selected range on its track, or on both tracks if the selection spans both lanes. No time is removed, and you can drag the edges or undo it. Mutes show as solid gray."),
            Row(label: "Mark as filler", keys: ["F"], check: ch("f", .markFiller),
                detail: "Mutes the selection and records it as a filler word the detector missed. It is saved with your review as feedback. Use the ⌥ keys to change its type."),
            Row(label: "Insert room", keys: ["G"], check: ch("g", .insertRoom),
                detail: "Adds silence to both tracks at the playhead (as long as the selection, or half a second), pushing everything after it later. Drag its handles to resize it."),
            Row(label: "Untangle", keys: ["U"], check: ch("u", .untangle),
                detail: "Fixes two people talking over each other. Drag across the interrupting phrase on its track, then press U. That phrase moves to play after the other host finishes, with room inserted so nothing overlaps. It does nothing if the other host isn't talking there, or keeps talking for more than 15 seconds."),
        ]),
        Group(title: "Review edits", rows: [
            Row(label: "Mute or remove", keys: ["Y"], check: ch("y", .judge(isFiller: true)),
                detail: "Applies the selected edit, saves your verdict, and moves to the next one. A suggested mute is muted, or cut if the other track is already muted there. A false start or repeat is removed. To correct the reason, change the edit's type: the audio stays the same."),
            Row(label: "Keep the audio", keys: ["N"], check: ch("n", .judge(isFiller: false)),
                detail: "Turns the selected edit off, so its audio stays as recorded. Your verdict is saved, and the selection moves to the next edit."),
            Row(label: "Enable / skip edit", keys: ["↩"], check: pos(.return, .toggleSelectedEdit),
                detail: "Switches the selected edit between applied and skipped, the same as its checkbox in the list."),
            Row(label: "Delete selected", keys: ["⌫"], check: pos(.delete, .deleteSelected),
                detail: "Deletes whatever is selected: an edit, a moved clip, inserted room or a chapter mark. A selected tightened pause goes back to its original length."),
            Row(label: "Reveal selected", keys: ["Z"], check: ch("z", .revealSelected),
                detail: "Scrolls the lanes so the selected edit or chapter and a few seconds around it are visible, and parks the playhead on it."),
            Row(label: "Restore tightened pause", keys: ["R"], check: ch("r", .restoreTightenCut),
                detail: "With Tightened showing, select a shortened pause and press R to put its original length back."),
            Row(label: "Undo / redo", keys: ["⌘Z", "⇧⌘Z"], check: nil, menuOnly: true,
                detail: "Steps back through your changes, or forward again. A drag of a handle or clip counts as one step."),
        ]),
        Group(title: "View", rows: [
            Row(label: "Zoom in", keys: ["=", "⌘="], check: ch("=", .zoom(2)), multitrackHelpKeys: ["=", "+"],
                detail: "Zooms the lanes in around the view. You can also pinch, or scroll with ⌘ held."),
            Row(label: "Zoom out", keys: ["-", "⌘-"], check: ch("-", .zoom(0.5)), multitrackHelpKeys: ["-"],
                detail: "Zooms the lanes out so you see more of the episode."),
            Row(label: "Zoom to fit", keys: ["⌘0"], check: cmd("0", .zoomToFit),
                detail: "Fits the whole episode in the window."),
            Row(label: "Pan", keys: ["←", "→"], check: pos(.left, .pan(-0.25)),
                detail: "Scrolls the lanes left or right by a quarter of the visible time."),
            Row(label: "Tightened pauses", keys: ["T"], check: ch("t", .toggleShowTightened),
                detail: "Shows or hides the long pauses that Tighten shortened, so you can see them on the lanes and select one to restore."),
            Row(label: "Show / hide mutes", keys: ["H"], check: ch("h", .toggleShowMutes),
                detail: "Hides the gray mute areas so only the audible waveform shows. Press it again to bring them back."),
            Row(label: "Edit list", keys: ["⌥⌘I"], check: nil, menuOnly: true,
                detail: "Shows or hides the edit list on the right."),
            Row(label: "This shortcuts card", keys: ["⌘K"], check: cmd("k", .toggleShortcuts),
                detail: "Opens or closes this card. Esc closes it too."),
        ]),
        Group(title: "Edit type", rows: [
            Row(label: "Filler", keys: ["⌥F"], check: opt("f", .typeSelection(.filler)),
                detail: "Mutes the selected range as a filler word (um, uh). With nothing dragged, it changes the selected edit's type instead, so F then ⌥P turns a new filler into a pop."),
            Row(label: "Noise", keys: ["⌥N"], check: opt("n", .typeSelection(.noise)),
                detail: "Mutes the selected range as background noise, or changes the selected edit to that type."),
            Row(label: "Cough / sneeze", keys: ["⌥C"], check: opt("c", .typeSelection(.cough)),
                detail: "Mutes the selected range as a cough or sneeze, or changes the selected edit to that type."),
            Row(label: "Pop", keys: ["⌥P"], check: opt("p", .typeSelection(.pop)),
                detail: "Mutes the selected range as a mouth or microphone pop, or changes the selected edit to that type."),
            Row(label: "Other", keys: ["⌥M"], check: opt("m", .typeSelection(.manual)),
                detail: "Mutes the selected range as something else, or changes the selected edit to that type."),
        ]),
        Group(title: "Tracks", rows: [
            Row(label: "Mute track A / B", keys: ["1", "2"], check: ch("1", .toggleMute(track: 0)),
                detail: "Silences track A (1) or B (2) while you listen. It lets you hear one host alone without changing the edit."),
            Row(label: "Solo track A / B", keys: ["⇧1", "⇧2"], check: ch("!", .toggleSolo(track: 0), shift: true, base: "1"),
                detail: "Plays only track A (⇧1) or B (⇧2). Solo wins over mute, as in a music editor."),
        ]),
        Group(title: "Chapters", rows: [
            Row(label: "Add at playhead", keys: ["⌘N"], check: cmd("n", .addChapter),
                detail: "Adds a chapter at the playhead and selects it."),
            Row(label: "Accept suggested", keys: ["⌘↩"], check: (EditorKeyStroke(key: .return, command: true), .acceptChapter),
                detail: "Accepts the selected suggested chapter so it is exported, then moves to the next one waiting for review."),
            Row(label: "Reject suggested", keys: ["⌥⌘⌫"], check: (EditorKeyStroke(key: .delete, command: true, option: true), .rejectChapter),
                detail: "Marks the selected suggestion as not a chapter start. It is kept as a label for the detector but not exported. Then moves to the next suggestion."),
            Row(label: "Nudge 0.5 s", keys: ["⌥⌘←", "⌥⌘→"], check: (EditorKeyStroke(key: .left, command: true, option: true), .nudgeChapter(-0.5)),
                detail: "Moves the selected chapter half a second earlier or later."),
            Row(label: "Previous / next chapter", keys: ["⌘[", "⌘]"], check: nil, menuOnly: true, multitrackHelpKeys: [],
                detail: "Selects the previous or next chapter."),
            Row(label: "Previous / next, then play", keys: ["⌥⌘[", "⌥⌘]"], check: (EditorKeyStroke(key: nil, characters: "[", charactersIgnoringModifiers: "[", command: true, option: true), .stepChapter(-1)),
                detail: "Selects the previous or next chapter and plays a few seconds around it."),
            Row(label: "Episode notes", keys: ["⌥⌘A"], check: nil, menuOnly: true,
                detail: "Attaches or replaces the show's notes document. Its topics are matched to chapters and offered as titles and links. The file itself is never changed."),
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
    /// The row under the pointer; its explanation shows at the foot of the card.
    @State private var hovered: ShortcutCatalog.Row?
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
                detailPane
                HStack(spacing: 18) {
                    Label("esc to close", systemImage: "escape")
                    Text("Type to filter")
                    Spacer()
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

    /// What the hovered row's key does. Its height is fixed so the card does not jump.
    private var detailPane: some View {
        HStack(alignment: .top, spacing: 14) {
            if let r = hovered {
                HStack(spacing: 6) { ForEach(r.keys.prefix(2), id: \.self) { KeyCap(text: $0) } }
                    .frame(minWidth: 90, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    Text(r.label).font(.headline)
                    Text(r.detail).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Point at a shortcut to see what it does.").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 78, alignment: .topLeading)
        .animation(nil, value: hovered)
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
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(hovered == r ? Color.accentColor.opacity(0.22) : .clear, in: .rect(cornerRadius: 7))
                                .contentShape(Rectangle())
                                .onHover { inside in
                                    if inside { hovered = r } else if hovered == r { hovered = nil }
                                }
                                .accessibilityElement(children: .combine)
                                .accessibilityHint(r.detail)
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
