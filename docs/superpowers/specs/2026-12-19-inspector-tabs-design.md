# Multitrack inspector: Edits | Chapters | Notes tabs (#264)

Size: small change.

## Intent
The inspector stacks 13 filter chips, 3 toggles, a chapters pane, a draggable divider, an edits pane and a detail panel. Chapters and edits are different jobs; show one list at a time.

## Approaches
1. **Extend the sidebar picker with a Chapters tab (chosen).** Smallest change; the picker already exists for Edits | Notes.
2. One merged list with chapters as section headers and a Filter popover. Large list rewrite; passed over.
3. A whole-editor Edit | Chapters mode. Bigger conceptual change; passed over.

## Design
- Picker is always shown: **Edits | Chapters | Notes**. Notes only when the episode has notes. The Chapters label carries the count of suggestions still pending.
- **Edits tab:** kind chips (all kept), the three toggles, edit list, edit detail panel. The Chapters chip is removed.
- **Chapters tab:** summary ("1 accepted · 2 suggested") with an **Accept all** button, the chapter list (dashed-circle toggle from #263), chapter detail panel at full height. No divider, no chips.
- Chapter marks on the tracks are always shown (decision: option A). `showChapters` is removed.
- Selecting a chapter (track click, stepping) switches to the Chapters tab; selecting an edit switches to Edits. ⌘↩ and ⌥⌘⌫ keep acting on the selected chapter.
- Remove the chapter/edit divider and pane-height logic.
- Tests: tab switching on selection; Accept all.

## Non-goals
Collapsing the 13 chips behind "+ N more"; any change to the lanes.

## Left to the builder
Exact tab-count wording, Accept all undo grouping (one undo step), iPad layout parity.
