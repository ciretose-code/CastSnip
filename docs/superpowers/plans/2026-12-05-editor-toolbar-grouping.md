# Editor Toolbar Grouping Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the eight per-pass split buttons in the multitrack editor toolbar with two grouped menus, Clean Up and Find, keeping Chapters, Auto Edit and Mix & Open as they are.

**Architecture:** Two small model additions (combined counts and a Find "Run All") carry the logic and are unit tested. The view then swaps `passMenu` and `contentMenu` for `cleanUpMenu` and `findMenu`, built from the existing per-pass model calls. No pass behavior changes.

**Tech Stack:** Swift, SwiftUI `Menu`, Swift Testing (`CastSnipTests` only). Do NOT run `CastSnipUITests` (user rule).

**Spec:** `docs/superpowers/specs/2026-12-05-editor-toolbar-grouping-design.md`

## Global Constraints

- Toolbar order: navigation group (Close, Import Tracks, Play); Auto Edit, Clean Up ▾, Find ▾, Chapters ▾; primary group (Mix & Open split button, Edit List toggle).
- Menu names exactly "Clean Up" and "Find". Chapters stays its own menu.
- Clean Up rows: Remove Silence, Remove Fillers, Tighten. Find rows: False Starts, Repeats, Flagged Words, Content, then the four Content toggles (Long Restarts, Edit Cues, Content Sections / meta talk, Crosstalk).
- Each pass row shows its own applied count and has Run (Run Again once done) and Clear. Clear keeps its current enablement (`tightenActive` for Tighten, count > 0 otherwise).
- Both menus are disabled when `model.plan == nil || model.isBusy`, as today.
- One shared "Settings…" item per menu (`SettingsLink`).
- Auto Edit and Mix & Open stay one click.
- The existing `.help` text for each pass moves onto its menu items. Do not delete it.
- "ciretose" is always lowercase if it appears anywhere.
- New tests go in existing test files (avoids regenerating the XcodeGen project).

## Review Focus

- No tracks loaded (`plan == nil`): counts are 0 and both menus are disabled, not crashing.
- Flagged Words list empty: Find ▸ Run All still runs False Starts, Repeats and Content; the flagged-words message appears but does not abort the rest.
- Run All with the transcript not yet made: it is built once, not once per pass.
- Tighten applied but no silence or fillers (and the reverse): Clean Up count equals the sum of whatever is present.
- Busy: opening a menu mid-run offers nothing clickable.

---

### Task 1: Group counts on the model

**Files:**
- Modify: `CastSnip/MultitrackEditorModel.swift` (add near `autoEditAll`, line ~582)
- Test: `CastSnipTests/ContentPassEditorTests.swift`

**Interfaces:**
- Produces: `MultitrackEditorModel.cleanUpCount: Int` and `MultitrackEditorModel.findCount: Int`, both read-only computed properties used by Task 3's menu labels.
  - `cleanUpCount` = `plan.silenceMutes.count` + filler edits + `plan.tightenCuts.count`.
  - `findCount` = edits of kind `.falseStart`, `.repeatPhrase`, `.flaggedWord` with `proposal != nil`, plus `contentCount`.
  - Both are 0 when `plan == nil`.

- [ ] **Step 1: Write the failing tests** in `ContentPassEditorTests.swift`, reusing its `loadedModel(_:cues:quiet:settings:)`, `waitReady`, `tempDir`, `freshDefaults` helpers:
  - `cleanUpCountIsZeroWithoutAPlan`: a fresh `MultitrackEditorModel` (no tracks) has `cleanUpCount == 0 && findCount == 0`.
  - `cleanUpCountSumsSilenceFillersAndTighten`: load with `quiet: 6.0..<9.0`, run `model.removeSilence()` then `model.tighten()` (await `waitReady` after each); `#expect(model.cleanUpCount == (model.plan?.silenceMutes.count ?? 0) + (model.plan?.tightenCuts.count ?? 0))` and `#expect(model.cleanUpCount > 0)`.
  - `findCountSumsTranscriptPasses`: load with `cues: ["let me start over"]`, run `model.detectContent()`; `#expect(model.findCount == model.contentCount)` and `> 0`.
- [ ] **Step 2: Run to verify they fail** (compile error: no such member):
  `xcodebuild test -scheme CastSnip -destination 'platform=macOS' -only-testing:CastSnipTests/ContentPassEditorTests`
- [ ] **Step 3: Implement** both properties as above in `MultitrackEditorModel.swift`.
- [ ] **Step 4: Run the same command; expect PASS.**
- [ ] **Step 5: Commit** `git add CastSnip/MultitrackEditorModel.swift CastSnipTests/ContentPassEditorTests.swift && git commit -m "Add combined Clean Up and Find counts to the editor model."`

### Task 2: Find "Run All"

**Files:**
- Modify: `CastSnip/MultitrackEditorModel.swift` (next to `detectRestarts`, line ~602)
- Test: `CastSnipTests/ContentPassEditorTests.swift`

**Interfaces:**
- Consumes: `detectRestarts(_:)`, `detectFlaggedWords()`, `detectContent()`, `ensureTranscript(session:sources:)`.
- Produces: `func detectAllFindPasses()` on `MultitrackEditorModel`. One busy run that makes the transcript once, then applies False Starts, Repeats and Content, plus Flagged Words when `flaggedWords.hasAnything`. Used by Task 3's "Run All".

- [ ] **Step 1: Write the failing tests**:
  - `runAllFindRunsEveryTranscriptPass`: `loadedModel(dir, cues: ["let me start over"], …)`, call `model.detectAllFindPasses()`, `await waitReady(model)`; `#expect(model.contentCount > 0)` and the model status is not `.failed`.
  - `runAllFindWithNoFlaggedWordsStillRunsTheOthers`: same, with an empty flagged-words list; `#expect(model.contentCount > 0)`; the "Add words to flag" message may be absent. No pass is skipped because of it.
- [ ] **Step 2: Run to verify they fail** (same command as Task 1).
- [ ] **Step 3: Implement `func detectAllFindPasses()`** in `MultitrackEditorModel.swift`. Follow the `run(_:actionName:…)` pattern used by `detectRestarts`: call `ensureTranscript` once inside a single `run` closure and apply each pass to the plan in sequence, so there is one undo step named "Find All". Do not call the four public `detect…` methods back to back (each starts its own busy run). Skip flagged words quietly when `!flaggedWords.hasAnything`.
- [ ] **Step 4: Run the tests; expect PASS.**
- [ ] **Step 5: Commit** `git commit -am "Add a one-transcript Run All for the Find passes."`

### Task 3: Swap the toolbar for Clean Up and Find

**Files:**
- Modify: `CastSnip/MultitrackEditorView.swift` — `toolbar` (lines 94-150), `passMenu` (162-175), `contentMenu` (178-198), empty-state text (line 292), Mix tooltip (line 804).

**Interfaces:**
- Consumes: Task 1 `cleanUpCount`/`findCount`, Task 2 `detectAllFindPasses()`, existing `autoEditAll()`, per-pass run/clear methods, `contentPass` store toggles.
- Produces: `private var cleanUpMenu: some View`, `private var findMenu: some View`, and `private func passItems(_ title: String, _ icon: String, count: Int?, run:clear:about:doneWord:canClear:) -> some View` (a `Menu` submenu per pass, replacing `passMenu`).

- [ ] **Step 1: Replace `passMenu` with `passItems`.** It returns a `Menu(title-with-count, systemImage:)` submenu containing `Button(done ? "Run Again" : "Run")` and `Button("Clear").disabled(!(canClear ?? done))`, with the same `.help` text and the same `count`/`doneWord` rules as today.
- [ ] **Step 2: Add `cleanUpMenu`.** A `Menu` labelled "Clean Up" (with `model.cleanUpCount` when > 0, icon `wand.and.sparkles` or similar) containing the three `passItems` (Silence, Fillers, Tighten, same arguments as today's buttons), a Divider, `Button("Run All Three") { model.autoEditAll() }`, and `SettingsLink { Text("Settings…") }`. Disabled when `model.plan == nil || model.isBusy`.
- [ ] **Step 3: Add `findMenu`.** A `Menu` labelled "Find" (with `model.findCount` when > 0) containing the four `passItems` (False Starts, Repeats, Flagged Words, Content: arguments copied from the current toolbar and `contentMenu`), a Divider, the four Content `Toggle`s moved from `contentMenu`, a Divider, `Button("Run All") { model.detectAllFindPasses() }`, and one `SettingsLink`. Keep the "Edit Cues (list empty)" label logic. Same disabled rule.
- [ ] **Step 4: Update `toolbar`.** Middle group becomes: Auto Edit button (unchanged), `cleanUpMenu`, `findMenu`, `chaptersMenu`. Delete the old `passMenu` call sites and `contentMenu`.
- [ ] **Step 5: Update copy.** Line 292: "…Then use Auto Edit, or Clean Up and Find from the toolbar, in any order, and review each edit." Line 804: change "Tighten (in the toolbar)" to "Tighten (in the Clean Up menu)".
- [ ] **Step 6: Build and run the unit tests:** `xcodebuild test -scheme CastSnip -destination 'platform=macOS' -only-testing:CastSnipTests`. Expect PASS. Never run `CastSnipUITests`.
- [ ] **Step 7: Check it in the real app.** Run the app, use Help → Open Sample Episode (or Import Tracks), and confirm: the bar shows about 7 controls with no `»` overflow at default width; each menu opens; a Run, a Clear and Run All work; counts appear on the menu labels; both menus are greyed out before tracks load and while busy.
- [ ] **Step 8: Commit** `git commit -am "Group the editor pass buttons into Clean Up and Find menus."`

---

## Self-review notes
- Spec coverage: toolbar layout and group contents (Task 3), counts on labels (Task 1 → Task 3), Run All items (Tasks 2-3), shared Settings… (Task 3), disabled rules (Task 3), copy updates (Task 3 step 5). Pass behavior, model and sidebar are untouched.
- Open point carried from the spec: "Run All Three" is identical to the Auto Edit button (`autoEditAll`). It is kept as specified. It could be dropped later if it reads as redundant.
