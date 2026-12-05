# Launch Page Workflow Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Redraw the start screen as the Edit → Finish workflow: two host lanes merge into one edited episode, an arrow leads to Finish. Mac gets a flow canvas, iPad a stacked funnel above the Imported list.

**Architecture:** Pure, tested logic (`HostLanes`, `WorkflowCopy`, `PadFunnelLayout`) feeds small shared SwiftUI pieces (`MergeShape`, `HostLaneView`) that both platforms compose. Mac replaces `StartView`'s two-pane `HStack`; iPad embeds a funnel header at the top of `ImportedListView`. All drop/choose/continue/open behavior is reused, not rewritten.

**Tech Stack:** Swift, SwiftUI (macOS 26.6 / iOS 26), Swift Testing (`@Test`, `#expect`), XcodeGen.

**Spec:** `docs/superpowers/specs/2026-12-05-launch-page-workflow-design.md`

## Global Constraints

- Stage 2 is named **Finish**; labels are exactly "Step 1 · Edit" and "Step 2 · Finish". Never "Polish", and no "master", "publish" or "upload" wording on the start screen.
- Mac and iPad share one source tree (`CastSnip/`, with `Platform/iOS` and `Platform/macOS`); shared files must compile for both. Platform-only code goes under `#if os(macOS)` / `#if os(iOS)` or in the `Platform/` folders.
- `EmptyPodcastView` keeps `EditorAccessibility.emptyEditor` identifier, its label/hint and the ⌘O shortcut.
- Run tests with `CastSnipTests` only. Never run `CastSnipUITests`.
- The iPad "Edit Host Tracks" button in `ImportedListView.actions` stays as is, including `.disabled(true)`.
- Colors: Host A blue, Host B orange, merged episode purple, Finish green, built from system colors (`.blue`, `.orange`, `.purple`, `.green`) so Light and Dark work.
- Respect Reduce Motion for any animation; the decorative diagram is `accessibilityHidden(true)`; the text cards carry the meaning.
- New `.swift` files only count once they're in the Xcode project. After creating files run `xcodegen`, then `git diff CastSnip.xcodeproj` and discard hunks that only change `DEVELOPMENT_TEAM` (see `project.yml` header). Commit the real additions.
- Commit message trailer: `Co-Authored-By: Claude Sonnet 5.5 <noreply@anthropic.com>`. Work on a branch, not `main`.

## Review Focus

- Dropping one file, then the second (A then B): lane A fills first, lane B pulses, then the editor opens, as today.
- Dropping two files at once in reverse name order: lanes still show A = name-sorted first (`Workspace.ordered`).
- Dropping the same file twice, or a non-audio file: nothing opens and the lanes don't show it.
- No saved edits: the Continue block is absent (no empty heading); with more than 5, only 5 show.
- iPad with zero imported files: the funnel still shows with empty lanes, above the existing "Nothing imported yet" state.
- iPad selection toggled off or Select pressed Done: lanes empty again.
- Very long filenames in a lane: truncated in the middle, never widening the card.
- Narrow Mac window and Dynamic Type: cards stack instead of clipping (Task 3).

---

### Task 1: Lane state and workflow copy (pure logic)

**Files:**
- Create: `CastSnip/WorkflowFlow.swift`
- Test: `CastSnipTests/WorkflowFlowTests.swift`

**Interfaces:**
- Produces:
  - `struct HostLanes: Equatable { let a: URL?; let b: URL?; var isComplete: Bool; var filledCount: Int; var nextEmptyLane: Lane?; static let empty: HostLanes; init(pending: URL?); init(selection: Set<URL>) }` and `enum Lane { case a, b }`
  - `enum WorkflowCopy` with static strings: `editLabel`, `finishLabel`, `editTitle`, `editDetail`, `finishTitle`, `finishDetail`, `finishRows: [(title: String, detail: String)]`, `encodeChip`, `skipHeading`, `skipDetail`, `padFinishHint`, `padSelectHint`
  - `enum PadFunnelLayout { static let compactAfterFiles = 6; static func isCompact(fileCount: Int, narrow: Bool) -> Bool }`

- [ ] **Step 1: Write the failing tests** in `WorkflowFlowTests.swift` (`import Testing`, `@testable import CastSnip`):
  - `emptyLanesAreIncomplete`: `HostLanes.empty` has `a == nil`, `b == nil`, `!isComplete`, `filledCount == 0`, `nextEmptyLane == .a`.
  - `pendingTrackFillsLaneA`: `HostLanes(pending: URL(fileURLWithPath: "/x/jon.mp3"))` has `a` = that URL, `b == nil`, `filledCount == 1`, `nextEmptyLane == .b`.
  - `nilPendingIsEmpty`: `HostLanes(pending: nil) == .empty`.
  - `selectionIsOrderedByNameWithAFirst`: selection `{ /x/mostly_eric.mp3, /x/jon.mp3 }` gives `a` = jon, `b` = mostly_eric, `isComplete`, `nextEmptyLane == nil`.
  - `oneSelectedFillsAOnly`: single URL → `filledCount == 1`, `b == nil`.
  - `selectionBeyondTwoKeepsTheFirstTwoOrdered`: three URLs → `a`/`b` are the first two in `Workspace.ordered` order (the list caps at two, this guards the model).
  - `finishNeverPromisesMasteringOrUpload`: no string in `WorkflowCopy` (including `finishRows`) contains "master", "publish" or "upload" (case-insensitive) or "polish".
  - `stageLabelsAreExact`: `WorkflowCopy.editLabel == "Step 1 · Edit"`, `finishLabel == "Step 2 · Finish"`.
  - `finishRowsCoverChaptersTitleSummaryAndArt`: `finishRows.count == 3`; titles are "Chapters", "Episode title & summary", "Chapter art".
  - `padHintsPointAtFinish`: `padFinishHint` and `padSelectHint` both contain "Finish".
  - `padFunnelCollapsesForLongListsOrNarrowSizes`: `isCompact(fileCount: 6, narrow: false) == false`, `isCompact(fileCount: 7, narrow: false) == true`, `isCompact(fileCount: 0, narrow: true) == true`.

- [ ] **Step 2: Run to verify they fail.** Run: `xcodebuild test -scheme CastSnip -destination 'platform=macOS' -only-testing:CastSnipTests/WorkflowFlowTests 2>&1 | tail -20`. Expected: build fails ("cannot find 'HostLanes' in scope").

- [ ] **Step 3: Implement `WorkflowFlow.swift`.** `HostLanes(selection:)` sorts with `Workspace.ordered` and takes the first two. Copy values are fixed by the spec: Edit detail keeps today's sentence ("Drop both hosts' raw tracks here to remove silence, fillers and long pauses, then review every edit."); `finishTitle` is "Get it ready to share" (the mockup said "publish", but the anti-goals and the copy test forbid promising publishing); `encodeChip` "Encode MP3"; `skipHeading` "Already have a finished mix?"; `skipDetail` "Drop one audio file to jump straight to Finish."; `padFinishHint` "Tap a file below to open it in Finish."; `padSelectHint` "Tap Select to pick two host tracks for Edit." `PadFunnelLayout.isCompact` is `narrow || fileCount > compactAfterFiles`.

- [ ] **Step 4: Add the new files to the project** (`xcodegen`, discard team-only hunks) and rerun Step 2's command. Expected: all `WorkflowFlowTests` pass.

- [ ] **Step 5: Commit** (`git add CastSnip/WorkflowFlow.swift CastSnipTests/WorkflowFlowTests.swift CastSnip.xcodeproj` then `git commit -m "Add lane state and workflow copy for the launch page"`).

---

### Task 2: Shared diagram pieces (shapes and lane view)

**Files:**
- Create: `CastSnip/WorkflowDiagram.swift`
- Test: `CastSnipTests/WorkflowDiagramTests.swift`

**Interfaces:**
- Consumes: `HostLanes`, `Lane` from Task 1.
- Produces:
  - `struct MergeShape: Shape` — two curves from the left edge (at y = 25% and 75% of the rect) joining at the rect's right-middle. `static func joinPoint(in rect: CGRect) -> CGPoint`.
  - `struct VerticalMergeShape: Shape` — same, top to bottom (x = 20% / 80% at the top, joining at bottom-middle). `static func joinPoint(in rect: CGRect) -> CGPoint`.
  - `struct FlowArrow: View` — the merged episode line plus a green arrowhead pointing right; `FlowArrowDown` pointing down.
  - `struct HostLaneView: View { init(lane: Lane, file: URL?, isNext: Bool, compact: Bool = false) }` — badge A/B (blue/orange), dashed drop-slot border when empty, filename (middle-truncated, one line) with a ✓ when filled, "drop track" hint when empty, placeholder waveform (`PlaceholderWaveform`, static bars from a seeded generator); when `isNext`, a gentle opacity pulse unless `accessibilityReduceMotion` is on.

- [ ] **Step 1: Write the failing tests** in `WorkflowDiagramTests.swift`:
  - `mergeJoinsAtRightMiddle`: for rect `CGRect(x: 0, y: 0, width: 84, height: 220)`, `MergeShape.joinPoint(in:) == CGPoint(x: 84, y: 110)`.
  - `mergePathStaysInsideItsRect`: `MergeShape().path(in: rect).boundingRect` is contained in rect (use `rect.insetBy(dx: -0.5, dy: -0.5).contains(...)`).
  - `verticalMergeJoinsAtBottomMiddle`: for `CGRect(x: 0, y: 0, width: 400, height: 70)`, `VerticalMergeShape.joinPoint(in:) == CGPoint(x: 200, y: 70)`.
  - `waveformIsDeterministic`: `PlaceholderWaveform.bars(seed: 3, count: 40)` returns 40 values in 0…1 and equals a second call with the same seed.

- [ ] **Step 2: Run to verify they fail** (same command as Task 1 with `-only-testing:CastSnipTests/WorkflowDiagramTests`). Expected: "cannot find 'MergeShape'".

- [ ] **Step 3: Implement `WorkflowDiagram.swift`** to the interfaces above. File is platform-neutral SwiftUI (no AppKit/UIKit). Mark `MergeShape`, `FlowArrow` etc. `accessibilityHidden(true)` at their call sites in Tasks 3 and 4, not inside the types. `HostLaneView` combines its children into one accessibility element with label "Host A track, empty" / "Host A track, <filename>".

- [ ] **Step 4: Add to the project** (`xcodegen`, discard team-only hunks), run Step 2's command. Expected: PASS. Also build the iPad target: `xcodebuild build -scheme CastSnip-iPad -destination 'generic/platform=iOS' 2>&1 | tail -5` and expect `BUILD SUCCEEDED`.

- [ ] **Step 5: Commit** (`git commit -m "Add merge shapes and host lane view for the launch page"`).

---

### Task 3: Mac start screen as a flow canvas

**Files:**
- Modify: `CastSnip/StartView.swift` (the `StartView` struct, `HostTracksDropPane`, and the file header comment)
- Modify: `CastSnip/EmptyPodcastView.swift` (add `compact` mode)
- Test: `CastSnipTests/WorkflowFlowTests.swift` (add cases) plus a manual run (Step 5)

**Interfaces:**
- Consumes: `HostLanes`, `WorkflowCopy`, `MergeShape`, `FlowArrow`, `HostLaneView` (Tasks 1-2).
- Produces:
  - `EmptyPodcastView(compact: Bool = false)`. Default behavior unchanged. When `compact` is true: single row, small icon, heading `WorkflowCopy.skipHeading`, detail `WorkflowCopy.skipDetail`, and the same "Open..." button (⌘O) and drop handling; same accessibility identifier, label and hint.
  - macOS `StartView` body: `ViewThatFits` between a wide layout (Edit card · merge+arrow · Finish card, with Continue under the Edit card and the compact `EmptyPodcastView` under the Finish card) and a stacked layout (cards in a `VStack`, using `VerticalMergeShape`/`FlowArrowDown`) for narrow windows.
  - `private struct EditCard: View` (replaces `HostTracksDropPane`'s layout, keeps its `load(_:)` drop logic, `pending` state, "Choose Tracks…" button via `workspace.chooseHostTracks()` and drag-target outline); lanes render from `HostLanes(pending: pending)`.
  - `private struct FinishCard: View` — static: `finishLabel`, `finishTitle`, `finishDetail`, the three `finishRows`, `encodeChip`.
  - `private struct ContinueList: View` — the existing saved-edits block, hidden entirely when `MultitrackEditorModel.savedEdits()` is empty, capped at 5 rows, unchanged row content and `.help` text.

- [ ] **Step 1: Write the failing test** (extend `WorkflowFlowTests`): `startScreenDropRulesStillOrderByName` — `Workspace.ordered([/x/b.mp3, /x/a.mp3]).map(\.lastPathComponent) == ["a.mp3", "b.mp3"]` and `HostLanes(selection: [/x/b.mp3, /x/a.mp3]).a?.lastPathComponent == "a.mp3"`. (Guards that the redesign keeps lane order consistent with what opens.)

- [ ] **Step 2: Run it.** It should already pass (logic exists); this pins the contract before the UI refactor. Expected: PASS.

- [ ] **Step 3: Add `compact` to `EmptyPodcastView`** per the interface. Run `CastSnipTests/EmptyEditorCopyTests` and `ImportedFilesStoreTests`; expected PASS.

- [ ] **Step 4: Rewrite the macOS branch of `StartView`** per the interfaces. Keep `Workspace` untouched. Remove the old "Edit Metadata" overlay text. Update the file header comment ("Left: ... Right: ..." becomes a description of the Edit → Finish flow). Keep `#if os(iOS)` returning `ImportedListView()` for now (Task 4).

- [ ] **Step 5: Build and look at it.** `xcodebuild build -scheme CastSnip -destination 'platform=macOS' 2>&1 | tail -5` → `BUILD SUCCEEDED`. Then run the app and check, in both Light and Dark: (a) the flow reads left to right with the merge graphic aligned between the lane centers; (b) drop both sample files at once → editor opens; (c) drop one file → lane A fills, lane B pulses, drop the other → editor opens; (d) "Choose Tracks…" works; (e) shrink the window → layout switches to stacked; (f) with saved edits the Continue list shows ≤5 rows, with none the heading is absent; (g) drop one audio file on the Finish card's compact box → metadata editor opens; ⌘O still opens the panel. Take a screenshot of the default window and compare it against variant A in the mockup.

- [ ] **Step 6: Run the full unit suite**: `xcodebuild test -scheme CastSnip -destination 'platform=macOS' -only-testing:CastSnipTests 2>&1 | tail -15`. Expected: `TEST SUCCEEDED`.

- [ ] **Step 7: Commit** (`git commit -m "Redraw the Mac start screen as the Edit → Finish flow"`).

---

### Task 4: iPad funnel above the Imported list

**Files:**
- Create: `CastSnip/Platform/iOS/PadFunnelHeader.swift`
- Modify: `CastSnip/Platform/iOS/ImportedListView.swift` (insert the header; hint strings)

**Interfaces:**
- Consumes: `HostLanes`, `PadFunnelLayout`, `WorkflowCopy`, `VerticalMergeShape`, `FlowArrowDown`, `HostLaneView` (Tasks 1-2).
- Produces: `struct PadFunnelHeader: View { init(lanes: HostLanes, compact: Bool) }` — full: "Step 1 · Edit" caption, lanes A and B, vertical merge, "One edited episode" chip, down arrow, Finish card (label, `finishTitle`, rows summarized on one line, `encodeChip`, `padFinishHint`). Compact: one strip with two small lane chips, an arrow and a "Finish" chip.

- [ ] **Step 1: Implement `PadFunnelHeader.swift`** per the interface. The lanes come from the caller; the header owns no state.

- [ ] **Step 2: Insert it in `ImportedListView.body`** between the title row and the list/empty state: `PadFunnelHeader(lanes: HostLanes(selection: selecting ? selection : []), compact: PadFunnelLayout.isCompact(fileCount: store.files.count, narrow: sizeClass == .compact))`, with `@Environment(\.horizontalSizeClass) private var sizeClass`. Lanes read as empty whenever `selecting` is false. Do not touch `actions`, including the disabled "Edit Host Tracks" button. Replace the idle hint text in `hint` with `WorkflowCopy.padSelectHint` combined with `WorkflowCopy.padFinishHint` ("Tap a file to open it in Finish. Tap Select to pick two host tracks."); keep the `selecting` cases exactly as they are. Leave the context-menu "Edit Metadata" item as is. Update the file header comment for the funnel.

- [ ] **Step 3: Build the iPad target.** `xcodebuild build -scheme CastSnip-iPad -destination 'generic/platform=iOS' 2>&1 | tail -5` → `BUILD SUCCEEDED`; then `xcodebuild test -scheme CastSnip -destination 'platform=macOS' -only-testing:CastSnipTests 2>&1 | tail -5` → still `TEST SUCCEEDED` (shared code).

- [ ] **Step 4: Look at it in the iPad simulator** (XcodeBuildMCP: `build_run_sim` with the `CastSnip-iPad` scheme). Check: (a) empty library: funnel above "Nothing imported yet"; (b) Select, check one file → lane A fills with its name; check a second → lane B fills; (c) Done → lanes empty; (d) with more than 6 imported files or in a compact-width split, the compact strip shows; (e) tapping a file outside select mode still opens the metadata editor; (f) the bottom "Edit Host Tracks" button is still disabled; (g) Light/Dark and large Dynamic Type don't clip. Screenshot for the PR.

- [ ] **Step 5: Commit** (`git commit -m "Add the Edit → Finish funnel above the iPad Imported list"`).

---

### Task 5: Wrap up

**Files:**
- Modify: `docs/superpowers/specs/2026-12-05-launch-page-workflow-design.md` (only if implementation diverged)
- Modify: `README.md` only if it describes the old two-pane start screen (it currently doesn't; verify with `grep -n "start screen" README.md`).

- [ ] **Step 1: Self-check against the spec's goals and anti-goals**: drop-two path is still one step; Continue and skip-to-Finish are visible without extra clicks; no "Polish/master/publish/upload" strings (`grep -rniE "polish|mastering|publish|upload" CastSnip/WorkflowFlow.swift CastSnip/StartView.swift CastSnip/Platform/iOS/PadFunnelHeader.swift` returns nothing relevant).
- [ ] **Step 2: Final full run**: `xcodebuild test -scheme CastSnip -destination 'platform=macOS' -only-testing:CastSnipTests 2>&1 | tail -15` → `TEST SUCCEEDED`; iPad build succeeds.
- [ ] **Step 3: Ask Eric to review the screenshots** (Mac and iPad, Light and Dark) before opening a PR. Marketing screenshots (`marketing/listing`) are a follow-up, not part of this plan.
