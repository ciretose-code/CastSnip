# Inspector tabs Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Split the multitrack inspector into Edits | Chapters | Notes tabs so one list shows at a time (#264).

**Architecture:** An `InspectorTab` enum on `MultitrackEditorModel` replaces the Notes boolean as the source of truth (`showsNotesPanel` stays as a computed bridge). `EditListView` renders one tab's content; the stacked chapter/edit panes, the divider and the Chapters chip go away.

**Tech Stack:** SwiftUI (macOS + iPad), Swift Testing, `@Observable` model.

**Spec:** `docs/superpowers/specs/2026-12-19-inspector-tabs-design.md`

## Global Constraints

- "ciretose" is always lowercase. Never run `CastSnipUITests`; use `-only-testing:CastSnipTests/...`.
- Chapter marks are always drawn on the tracks: remove `showChapters`, do not replace it with another toggle.
- Every plan edit stays undoable; Accept all is exactly one undo step.
- Build check: `xcodebuild -scheme CastSnip -destination 'platform=macOS' build 2>&1 | grep -E 'error:|BUILD'`.
- iPad scheme (`CastSnip-iPad`) shares `EditListView`; it must still compile (the local simulator toolchain is broken, so check by reading, not building).

## Review Focus

- Episode has no notes and the user was on Notes when notes were removed: tab must fall back to Edits (`removeNotes` already sets `showsNotesPanel = false`; the bridge must map that to `.edits`).
- Selecting a chapter while on the Notes tab must not yank the user off Notes.
- Accept all with nothing pending is a no-op and creates no undo step; it skips rejected chapters and the user's own marks.
- Tab label count updates after accepting/rejecting and goes away at zero.
- A selected chapter that is hidden by no filter always appears in the Chapters list (it no longer depends on `showChapters`).

---

### Task 1: Model — tab state, Accept all, remove `showChapters`

**Files:**
- Modify: `CastSnip/MultitrackEditorModel.swift` (`showChapters` ~456, `showsNotesPanel` ~463, `playbackRevealID` ~352, `visibleChapters` ~1725, `selectedEditID`/`selectedChapterID` didSets ~357/~406, `selectChapter` ~1855, `addChapterAtPlayhead`, the Find Chapters `after:` closure ~1679)
- Test: `CastSnipTests/EditListFollowTests.swift`, new `CastSnipTests/InspectorTabTests.swift`

**Interfaces:**
- Produces:
  - `enum InspectorTab: String, CaseIterable, Sendable { case edits, chapters, notes }`
  - `var inspectorTab: InspectorTab` (default `.edits`)
  - `var showsNotesPanel: Bool` (computed: get `inspectorTab == .notes`; set `true` → `.notes`, `false` → `.edits`)
  - `var pendingChapterCount: Int` (detected chapters with `status == .pending`)
  - `func acceptAllPendingChapters()`

- [ ] **Step 1: Write failing tests** in `InspectorTabTests.swift` (`@Test func`s, `MultitrackEditorModel()`; for plan-backed ones copy the `loadedModel`/`suggestion` helpers' pattern from `MultitrackChapterTests.swift`):
  - `selectingAChapterSwitchesEditsToChapters`: set `selectedChapterID` to a chapter id while `inspectorTab == .edits` → `.chapters`.
  - `selectingAnEditSwitchesChaptersToEdits`: from `.chapters`, `select(editID, audition: false)` → `.edits`.
  - `selectionDoesNotLeaveNotes`: on `.notes`, selecting a chapter or an edit leaves `.notes`.
  - `showsNotesPanelBridgesTheTab`: setting `showsNotesPanel = true` gives `.notes`; `false` gives `.edits`.
  - `acceptAllAcceptsOnlyPendingSuggestionsInOneUndoStep`: three suggestions, reject one, add one of your own; after `acceptAllPendingChapters()` the two pending are `.accepted`, the rejected stays `.rejected`, your own is untouched, `pendingChapterCount == 0`, and one `undo.undo()` restores both to `.pending`.
  - `acceptAllWithNothingPendingMakesNoUndoStep`.
- [ ] **Step 2:** Run `-only-testing:CastSnipTests/InspectorTabTests`; expect compile failure (symbols missing).
- [ ] **Step 3:** Add `InspectorTab` and `inspectorTab`; make `showsNotesPanel` the computed bridge. In `selectedChapterID`'s didSet (non-nil branch) set `inspectorTab = .chapters` only when it is `.edits`; in `selectedEditID`'s didSet (non-nil) set `.edits` only when it is `.chapters`.
- [ ] **Step 4:** Add `pendingChapterCount` and `acceptAllPendingChapters()` next to `acceptChapter`: guard `!isBusy`, one `setPlan(p, actionName: "Accept All Chapters")` that sets every detected `.pending` mark to `.accepted`; return early with no `setPlan` when none are pending.
- [ ] **Step 5:** Delete `showChapters` and its uses: `visibleChapters` becomes `chapters`'s alias (or delete it and use `chapters`); `playbackRevealID` returns the chapter id unconditionally; drop the assignments in `selectChapter`, `addChapterAtPlayhead` and the Find Chapters `after:` closure. Fix `EditListFollowTests.soloAndShowAllLeaveChaptersAlone`: remove the `showChapters` assertions and the "Hidden chapters stay hidden" block.
- [ ] **Step 6:** Run `-only-testing:CastSnipTests` for `InspectorTabTests`, `EditListFollowTests`, `MultitrackChapterTests`, `MultitrackNotesTests`; expect all pass. Compile errors from view files that still read `showChapters` are expected until Task 2; do both tasks' edits before building if needed.
- [ ] **Step 7: Commit** `Inspector tabs: model state, Accept all, drop showChapters (#264)`.

### Task 2: View — tabs and single-pane content

**Files:**
- Modify: `CastSnip/MultitrackEditorView.swift` (`EditListView` body ~622, `editList` ~640, `chapterPane`, `editPane`, `paneHeights`, `chapterDivider`, `chapterFraction`/`chapterDragStart` ~618, `notesItems` ~548)
- Modify: `CastSnip/KeyboardShortcutsHelp.swift` / `ShortcutsOverlay.swift` only if they mention the Chapters chip or the divider (grep first)

**Interfaces:**
- Consumes: `inspectorTab`, `pendingChapterCount`, `acceptAllPendingChapters()`, `chapters` from Task 1.

- [ ] **Step 1:** In `EditListView.body`, always show `Picker("Sidebar", selection: $model.inspectorTab)` with `Text("Edits")`, `Text(chaptersTabTitle)` and, only when `model.notes != nil`, `Text("Notes")`, tagged by `InspectorTab`. `chaptersTabTitle` is `"Chapters"` or `"Chapters · \(n)"` when `pendingChapterCount > 0`. Switch on the tab: `.notes` → `NotesPanel`, `.chapters` → `chaptersTab`, `.edits` → `editsTab`.
- [ ] **Step 2:** `editsTab` = today's `editList` minus the Chapters chip, `GeometryReader` pane split, `chapterPane` and divider: kind chips, the toggles, a `Divider`, `editPane` filling the height, then the bounded detail panel (unchanged ScrollView).
- [ ] **Step 3:** `chaptersTab`: summary row (`"\(accepted) accepted · \(pending) suggested"` plus a `Button("Accept All")` disabled when `pendingChapterCount == 0` or `model.isBusy`), then `chapterPane` filling the height (empty state text `"No chapters"`), then the same bounded detail panel. Remove the pane's own "Chapters" caption since the tab names it.
- [ ] **Step 4:** Delete `paneHeights`, `chapterDivider`, `chapterFraction`, `chapterDragStart`, and the `showChapters` chip. In `notesItems`, the toggle button sets `model.inspectorTab = model.showsNotesPanel ? .edits : .notes`.
- [ ] **Step 5:** Build macOS; expect `BUILD SUCCEEDED`. Run `-only-testing:CastSnipTests` for `PadMultitrackTests` and `MultitrackNotesTests`.
- [ ] **Step 6:** Relaunch the app (build into the scratchpad derived-data folder), open the sample episode, run Find Chapters, confirm by hand: tabs switch, track click on a chapter jumps to Chapters, clicking an edit row returns to Edits, Accept all works and ⌘Z undoes it in one step, ⌘↩ still accepts.
- [ ] **Step 7: Commit** `Inspector: Edits | Chapters | Notes tabs (#264)`, push, open a PR that closes #264.
