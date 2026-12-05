# Editor toolbar: group the pass buttons

## Intent
The multitrack editor toolbar has 13 controls. Eight are the same split button (run a pass; the arrow has Run Again / Clear / Settings…). The bar is crowded, overflows at normal window widths, and every Settings… item opens the same pane. Simplify it without hiding any pass.

## Goals
- About 7 toolbar controls instead of 13, ordered by workflow: tracks, edit, review, export.
- Every existing pass stays reachable, with its count, Run, Clear and its explanatory help text.
- Auto Edit and Mix & Open stay one click.

## Non-goals
- No change to pass behavior, the model, or the edit list sidebar.
- No new passes, and no change to which Settings pane opens.

## Anti-goals
- Don't lose the applied counts (e.g. "Remove Fillers (8)"). They must stay visible somewhere.
- Don't make Auto Edit or Mix & Open take more clicks.

## Approaches considered
- **A. Grouped menus (chosen).** Two menus split by input: Clean Up (audio) and Find (transcript). Smallest change; everything stays in two clicks.
- B. Passes move to the sidebar. Cleanest bar, but running passes would depend on the sidebar being visible. Bigger change.
- C. One "Passes" menu. Fewest controls, but no per-pass Clear and always two clicks.

## Design
Toolbar, left to right:

1. Navigation group (unchanged): Close, Import Tracks, Play.
2. Edit group: **Auto Edit** (unchanged), **Clean Up ▾**, **Find ▾**, **Chapters ▾** (unchanged).
3. Primary group (unchanged): Mix & Open split button, Edit List toggle.

**Clean Up ▾** shows the total applied count on its label. Rows: Remove Silence, Remove Fillers, Tighten. Each row shows its count and has Run (Run Again when done) and Clear. Then "Run All Three" and one "Settings…".

**Find ▾** shows the total count on its label. Rows: False Starts, Repeats, Flagged Words, Content, each with count, Run and Clear. Then the Content toggles (Long Restarts, Edit Cues, Meta Talk, Crosstalk). Then "Run All" and one "Settings…".

Both menus stay disabled while `model.plan == nil || model.isBusy`, as the buttons are today.

## Constraints
- Native SwiftUI `Menu`; rows with inline Run/Clear buttons may need to be two menu items per pass (Run X / Clear X) in a submenu, since macOS menus don't render buttons inside rows. Mockup is indicative.
- Existing `.help` text for each pass should move onto its menu items.
- Keep `passMenu`'s `count`, `doneWord` and `canClear` semantics.

## Left to the builder
- Exact menu structure (submenu per pass vs flat Run/Clear items).
- Whether "Run All" under Find runs the passes sequentially or only triggers the shared transcript once (preferred: one transcript, then each pass).
- Label and icon for the two new menus.
- Updating the empty-state text at `MultitrackEditorView.swift:292` ("run Remove Silence, Remove Fillers and Tighten from the toolbar") and the Mix tooltip at line 804 to match.

## My calls (change if wrong)
- Clean Up / Find as menu names.
- Chapters stays separate: it's structure, not an edit pass.
- "Run All" items are new, small additions in each menu.
