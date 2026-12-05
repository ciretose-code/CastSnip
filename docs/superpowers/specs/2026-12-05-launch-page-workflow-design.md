# Launch page: show the Edit → Finish workflow

## Intent
CastSnip is two stages: **Edit** (two host tracks are cleaned up and reviewed, then mixed into one episode) and **Finish** (chapters, title, summary, art, then Encode MP3). Today the start screen (`StartView`) is two unrelated-looking panes, "Edit Host Tracks" and "Edit Metadata", and nothing says the first feeds the second. The start screen should draw the workflow: two tracks merge into one, an arrow leads to Finish.

## Goals
- A new user sees the whole pipeline (two tracks → edited episode → Finish → MP3) without reading.
- The two drop targets are drawn as the two incoming tracks (Host A, Host B).
- Mac and iPad both tell the same story, each in its own layout.
- Keep every existing entry point: two-track drop/choose, one-file drop/open (⌘O), Continue saved edits, and on iPad the Imported list.

## Non-goals
- No change to editor behavior, the Finish (metadata) editor, import/encode, or saved-edit logic.
- No new onboarding, tutorial, or animation beyond fill states for the lanes.

## Anti-goals
- Don't make the common path (drop two tracks) take more steps.
- Don't hide Continue or the "skip to Finish" drop behind extra UI.
- Don't let the diagram imply processing that doesn't happen (no "mastering", no upload/publish).

## Approaches considered
- **A. Flow canvas (chosen for Mac).** Window is the diagram: stage cards with lanes and a merge/arrow graphic between. Keeps today's two drop targets, mostly a layout change.
- B. Metro line. Route map on top, drop panels below. More diagrammatic than app-like; two places to look.
- **C. Stacked funnel (chosen for iPad).** Same story top to bottom; works in narrow widths.
- Name for stage 2: Polish, Produce, Finish, Package, Publish, Master. **Finish** chosen: it pairs with Edit, matches the contents (metadata plus encode), and doesn't promise audio mastering or upload.

## Design

### Mac (variant A)
`StartView` becomes a three-column flow, left to right:

1. **Edit card** ("Step 1 · Edit", "Edit the host tracks"): copy keeps the existing sentence about removing silence, fillers and long pauses and reviewing every edit. Two lanes, Host A (blue) and Host B (orange), each a dashed drop slot with a faint placeholder waveform. "Choose Tracks…" button. The card is the drop target as today (`HostTracksDropPane.load`); the single-pending-track state (first file dropped, waiting for the second) fills lane A and prompts for lane B.
2. **Merge + arrow graphic**: two curves from the lanes join into one purple line, then a green arrow into the Finish card. A SwiftUI `Shape` (or Canvas), not an image.
3. **Finish card** ("Step 2 · Finish", "Get it ready to share"): rows for Chapters, Episode title & summary, Chapter art; ends in an "Encode MP3" chip. Informational, not a button.

Under the flow: **Continue where you left off** under the Edit card (existing saved-edit list, up to 5), and **"Already have a finished mix?"** under the Finish card: the existing single-file drop target (`EmptyPodcastView`) shown compactly, with its Open… button (⌘O).

Lane fill state: when files are chosen, lanes show the filename and a real or placeholder waveform; while only one is dropped, the other lane pulses.

### iPad (variant C, adapted)
iPad's start screen is the Imported library (`ImportedListView`): files are imported, then the user taps Select and checks two for a multitrack edit, or taps one to open in the Finish editor. A pure drop-two-files funnel doesn't fit, so:

- A stacked funnel header (Host A lane, Host B lane, vertical merge, "One edited episode", down arrow, "Finish" card) sits above the Imported list.
- The lanes show the files currently selected (empty until then; the list already caps the selection at two). The existing "Edit Host Tracks" button in the list's bottom bar stays exactly as it is, including being disabled until the multitrack editor ships on iPad; the funnel adds no second button.
- Tapping a single file still opens it in the Finish editor; the Finish card carries the hint "Tap a file below to skip to Finish."
- The list, Import…, Select/Done, long-press actions and the empty state stay as they are, below the funnel. The funnel collapses to a compact strip when the list has many files or in a narrow size class.

### Copy and naming
Stage labels: "Step 1 · Edit", "Step 2 · Finish". Update user-facing strings that call the second stage "Edit Metadata" on the start screen. Menu items and the editor's own titles are untouched for now.

### Colors
Host A blue, Host B orange, merged episode purple, Finish green, from the system accent and semantic colors so Light/Dark both work. Mockup values are indicative.

## Constraints
- `EmptyPodcastView` is also used as the single-file target; its accessibility identifier (`EditorAccessibility.emptyEditor`), label, hint and ⌘O must keep working. Don't run `CastSnipUITests` unless Eric asks.
- The iOS `StartView` branch uses `ImportedListView`; lane state on iPad is driven by its `selection`, so the funnel is built inside `ImportedListView` (no state is lifted out).
- Dropping two files at once or one at a time (A then B) must keep working, including name-sorted ordering via `Workspace.ordered`.
- Voice and Reduce Motion: the lane pulse and any connector animation respect `accessibilityReduceMotion`; the diagram graphic is `accessibilityHidden`, with the text cards carrying the meaning.

## Left to the builder
- Exact sizing, curve shapes and spacing; whether waveform placeholders are static or drawn from the dropped file.
- Where the narrow-window breakpoint for the Mac layout falls (the Mac can reuse the iPad stack when narrow).
- Whether to share a `WorkflowDiagram` component between platforms.
- Updating marketing screenshots after the change.

## Mockups
`launch-mockups.html` (scratchpad, session-local): variants A, B and C, with a live stage-name switcher. Variant A and C are the chosen ones.
