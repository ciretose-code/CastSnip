//
//  MultitrackEditorView.swift
//  CastSnip
//
//  The main window's two-track waveform editor (start screen → Edit Host Tracks,
//  or File → New Multitrack Edit… ⇧⌘N). Tracks import
//  raw; Edit passes (Remove Silence, Tighten, Remove Fillers, False Starts,
//  Repeats) add layers; individual edits are listed on the right for
//  jumping, auditioning (±3 s) and editing.
//
//  Keys: Space play/pause · ↓/↑ (or J/K) next/previous edit · Y filler / N not a
//  filler (labels, then next) · Return apply/skip ·
//  ⌫ delete edit · P play edit · O play original · F mute selection as a
//  missed filler · M mute selection (other) · ⌥F/⌥N/⌥C/⌥P/⌥M mute the selection as
//  (or retype the selected edit to) Filler/Noise/Cough/Pop/Other · X cut selection
//  from both tracks · drag a selection (or a moved clip) to move it · U untangle crosstalk
//  · G insert room · T show/hide tightened pauses · R restore the selected pause · 1/2 mute A/B · ⇧1/⇧2 solo A/B · Z zoom to edit · ⌘0 fit · ⌘+/⌘− zoom
//  Chapters: ⌥⌘] / ⌥⌘[ next / previous chapter (plays around it) · ⌘↩ accept · ⌥⌘⌫ reject
//  · ⌥⌘← / ⌥⌘→ nudge 0.5 s · ⌘N add a chapter at the playhead · drag a marker (or its flag
//  in the ruler) to move it
//  Notes: Attach Notes… (Chapters menu, or File ▸ Attach Episode Notes… ⌥⌘A) or drop a .md, .docx,
//  .html, .rtf or .txt file on the editor; topics are matched to chapters and offered as titles
//

#if os(macOS)
import AppKit
#endif
import SwiftUI
import UniformTypeIdentifiers
import AutoEditKit

struct MultitrackEditorView: View {
    @Bindable var model: MultitrackEditorModel
    @Environment(\.undoManager) private var undoManager
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    /// Opens a mixed episode in the main CastSnip editor, with the sidecar the previous mix
    /// of this edit had (so what was typed on that mix can be carried over).
    var openInEditor: (URL, ChapterSidecar?) -> Void
    /// Leave the multitrack editor (back to the start screen).
    var close: () -> Void
    /// Keep metadata edits on the episode behind this editor before starting a mix.
    var checkpointEpisode: () -> Void
    @State private var notesDropTargeted = false
    /// The edit list side panel (right), hidden with the toolbar button or ⌥⌘I.
    @AppStorage("multitrackShowsEditList") private var showsEditList = true
    /// Read once: the inspector takes its ideal width only when it first appears.
    @State private var editListWidth: CGFloat

    static let editorMinimumWidth: CGFloat = 640

    /// `windowWidth` is the width of the window showing this editor, which may not be the key window.
    init(model: MultitrackEditorModel, windowWidth: CGFloat,
         openInEditor: @escaping (URL, ChapterSidecar?) -> Void, close: @escaping () -> Void,
         checkpointEpisode: @escaping () -> Void = {}) {
        self.model = model
        self.openInEditor = openInEditor
        self.close = close
        self.checkpointEpisode = checkpointEpisode
        _editListWidth = State(initialValue: Self.editListOpeningWidth(windowWidth: windowWidth))
    }

    /// A little over half of the window, but never so wide that the window has to grow to
    /// keep the editor's minimum width.
    static func editListOpeningWidth(windowWidth: CGFloat) -> CGFloat {
        max(300, min(windowWidth * 0.55, windowWidth - editorMinimumWidth))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .layoutPriority(1)
            Divider()
            if model.plan == nil {
                emptyState
            } else {
                TrackLanesView(model: model)
                    .frame(minHeight: 220)
                OverviewStrip(model: model)
                    .frame(height: 40)
                    .padding(.horizontal, 4)
                    .background(Color(platformColor: .platformWindowBackground))
                    .layoutPriority(1)
            }
            Divider()
            footer
                .layoutPriority(1)
        }
        #if os(macOS)
        .frame(minWidth: Self.editorMinimumWidth, minHeight: 520)
        #endif
        // A real inspector column: it starts below the toolbar (an HSplitView's divider ran up
        // through it), and it keeps the drag-to-resize divider.
        .inspector(isPresented: $showsEditList) {
            EditListView(model: model)
                #if os(macOS)
                .inspectorColumnWidth(min: 260, ideal: editListWidth)
                #else
                .playgroundInspectorSheetHost()
                .sheetHosts(isActive: sizeClass == .compact)
                .inspectorColumnWidth(min: 300, ideal: 380, max: 520)
                #endif
        }
        .onChange(of: model.chapterInspectorRevealRevision) {
            showsEditList = true
        }
        // Fade the card only. The same animation on this column animates every frame in it:
        // the first time a card appears, the header, overview and footer collapse and the
        // scrim misses the editor, and that layout stays until the next pass.
        .overlay {
            ZStack {
                if let run = model.autoEditRun {
                    AutoEditOverlayCard(run: run, dismiss: { model.dismissAutoEditOverlay() })
                        .transition(.opacity)
                } else if let run = model.chapterFindRun {
                    ChapterFindOverlayCard(run: run, dismiss: { model.dismissChapterFindOverlay() })
                        .transition(.opacity)
                } else if model.showsShortcuts {
                    ShortcutsOverlayCard(dismiss: { model.showsShortcuts = false })
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(model.autoEditRun != nil || model.chapterFindRun != nil || model.showsShortcuts)
            .animation(.easeOut(duration: 0.18),
                       value: model.autoEditRun == nil && model.chapterFindRun == nil && !model.showsShortcuts)
        }
        #if os(macOS)
        .focusedSceneValue(\.editorCommands, EditorCommands(
            addChapter: { model.addChapterAtPlayhead() },
            showReviewLabels: model.plan?.edits.isEmpty == false ? { revealReviewLabels() } : nil,
            isInspectorShown: showsEditList,
            toggleInspector: { showsEditList.toggle() }))
        #else
        .focusedSceneValue(\.editorCommands, EditorCommands(
            addChapter: { model.addChapterAtPlayhead() },
            isInspectorShown: showsEditList,
            toggleInspector: { showsEditList.toggle() }))
        #endif
        .onDrop(of: [.fileURL], isTargeted: $notesDropTargeted) { providers in dropNotes(providers) }
        .overlay {
            if notesDropTargeted, !model.isBusy {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 3).padding(6)
                    .overlay(Text(model.notes == nil ? "Drop to attach the episode notes" : "Drop to replace the episode notes")
                        .font(.headline).padding(8).background(.regularMaterial, in: .rect(cornerRadius: 8)))
                    .allowsHitTesting(false)
            }
        }
        .toolbar { toolbar }
        // Editor keys are caught at the window level so they work wherever focus is
        // (the edit list used to swallow Space and Return).
        #if os(macOS)
        .background { KeyMonitor(handleKey: handleKey) }
        #else
        .padEditorKeys(model)
        .background { PencilDoubleTapLayer(model: model) }
        #endif
        .onAppear {
            model.undoManager = undoManager
        }
        .onChange(of: undoManager) { model.undoManager = undoManager }
        .onChange(of: AutoEditSettingsStore.shared.settings) { model.applyLevelSettings() }
        .onDisappear { model.stop() }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            #if os(macOS)
            Button { close() } label: { Label("Close", systemImage: "xmark") }
                .help("Close this edit and return to the start screen (asks first if not exported)")
            Button { importTracks() } label: { Label("Import Tracks", systemImage: "square.and.arrow.down.on.square") }
                .help("Import Tracks: open both hosts' raw tracks (A, then B). They open unedited.")
                .disabled(passesLocked)
            #endif
            Button { model.togglePlay() } label: {
                Label(model.isPlaying ? "Pause" : "Play", systemImage: model.isPlaying ? "pause.fill" : "play.fill")
            }
            .help(model.isPlaying ? "Pause (Space)" : "Play the edited result from the playhead (Space)")
            .disabled(model.plan == nil || model.autoEditRun != nil || model.chapterFindRun != nil)
            #if os(iOS)
            .keyboardShortcut(.space, modifiers: [])   // on the Mac the key monitor handles Space
            #endif
        }
        ToolbarItemGroup {
            Button { model.autoEditAll() } label: { Label("Auto Edit", systemImage: "wand.and.stars") }
                .disabled(model.plan == nil || passesLocked)
                .help("Auto Edit: Remove Silence, Remove Fillers, every Find pass, then Tighten, in one step. Applies only what is confident; false starts, content and flagged words are listed for review.")
            cleanUpMenu
            findMenu
            chaptersMenu
        }
        ToolbarItemGroup(placement: .primaryAction) {
            // Split button: a click is the usual next step (Mix & Finish); the arrow has the rest.
            Menu {
                Button(EditorExportAction.mixAndOpen.title) { perform(.mixAndOpen) }
                Button(EditorExportAction.exportTracks.title) { perform(.exportTracks) }
            } label: { Label("Mix & Finish", systemImage: "square.and.arrow.up") }
            primaryAction: { perform(EditorExportAction.primary) }
            .help("Mix & Finish: mixes the edit and opens it in CastSnip for titles, chapters and art. "
                  + "The arrow also exports the two edited tracks for Ferrite.")
            .disabled(model.plan == nil || passesLocked || model.notesProgress != nil)
            Button { showsEditList.toggle() } label: { Label("Edit List", systemImage: "sidebar.trailing") }
                .help(showsEditList ? "Hide the edit list (⌥⌘I)" : "Show the edit list (⌥⌘I)")
        }
    }

    private func perform(_ action: EditorExportAction) {
        guard model.notesProgress == nil else { return }
        #if os(macOS)
        switch action {
        case .mixAndOpen: mixWithChapterCheck { mixAndOpen() }
        case .exportTracks: exportTracks()
        }
        #else
        padPerform(action)
        #endif
    }

    func mixWithChapterCheck(ask: (@MainActor (DialogRequest) -> Void)? = nil, mix: @escaping () -> Void) {
        model.confirmMixAndFinish(ask: ask, showInspector: { showsEditList = true }) {
            checkpointEpisode()
            mix()
        }
    }

    #if os(macOS)
    /// Debug menu ▸ Show Review Labels in Finder: save the labels now, then reveal the file.
    private func revealReviewLabels() {
        model.saveReviewNow()
        if let url = model.reviewLogURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }
    #endif

    /// One pass inside Clean Up or Find: a submenu with Run (Run Again once done) and Clear.
    private func passItems(_ title: String, _ icon: String, count: Int?, run: @escaping () -> Void, clear: @escaping () -> Void,
                           about: String, doneWord: String = "applied", canClear: Bool? = nil, passName: String? = nil) -> some View {
        let done = (count ?? 0) > 0
        let verb = done ? "Run Again" : "Run"
        return Menu {
            Button(passName.map { model.passTitle($0, whole: verb) } ?? verb) { run() }
            Button("Clear") { clear() }.disabled(!(canClear ?? done))
        } label: {
            Label(done ? "\(title) (\(count!))" : title, systemImage: icon)
        }
        .help(Self.passHelp(title, about: about, count: count, doneWord: doneWord))
    }

    /// Describes the pass and includes its count once there are results.
    static func passHelp(_ title: String, about: String, count: Int?, doneWord: String) -> String {
        "\(title): \(about)" + ((count ?? 0) > 0 ? " \(count!) \(doneWord); use Run Again, or Clear." : "")
    }

    /// The Find ▸ Clicks count includes clicks the user skipped.
    static let clicksPass = (
        about: "finds digital clicks (sharp spikes up to 2 ms wide, mostly in pauses) in each track's audio and mutes each one on its own track for about 10 ms. No transcript needed. Each is applied and listed as a Pop, so you can check or skip it. No time is removed.",
        doneWord: "found")

    /// Clean Up: the passes that work from the audio itself (silence, fillers, tighten).
    private var cleanUpMenu: some View {
        let total = model.cleanUpCount
        let kept = model.plan?.tightenOverrides.count ?? 0
        return Menu {
            passItems("Remove Silence", "speaker.slash", count: model.plan?.silenceMutes.count, run: model.removeSilence, clear: model.clearSilence,
                      about: "mutes each track where it stays quiet (threshold, minimum length and fade in Settings → Auto Edit). Shown grey; no time removed.")
            passItems("Remove Fillers", "waveform.badge.minus", count: model.plan?.edits.filter { $0.kind == .filler }.count,
                      run: model.detectFillers, clear: { model.clearEdits(of: .filler) },
                      about: "finds um/uh with the installed model. Confident ones are applied, the rest listed for review. Shown orange; mutes one track.", passName: "Remove Fillers")
            tightenItems
            Divider()
            Button("Run All Passes") { model.autoEditAll() }
            #if os(macOS)
            SettingsLink { Text("Settings…") }
            #endif
        } label: {
            Label(total > 0 ? "Clean Up (\(total))" : "Clean Up", systemImage: "scissors")
        }
        .disabled(model.plan == nil || passesLocked)
        .help("Clean Up: Remove Silence, Remove Fillers and Tighten, each with Run and Clear."
              + (total > 0 ? " \(total) applied." : "")
              + (kept > 0 ? " \(kept) pause\(kept == 1 ? "" : "s") kept." : ""))
    }

    /// Tighten inside Clean Up, plus restoring one pause or releasing every kept pause.
    private var tightenItems: some View {
        let cuts = model.plan?.tightenCuts.count ?? 0
        let kept = model.plan?.tightenOverrides.count ?? 0
        let about = "shortens pauses where both hosts are quiet (lengths in Settings → Auto Edit). Shown red-striped; removes time from both tracks."
        return Menu {
            Button(cuts > 0 ? "Run Again" : "Run") { model.tighten() }
            Button("Clear") { model.clearTighten() }.disabled(!model.tightenActive)
            Divider()
            Button("Restore Selected Pause") { model.restoreSelectedTightenCut() }
                .disabled(model.selectedTightenCut == nil)
            Button(kept > 0 ? "Clear Kept Pauses (\(kept))" : "Clear Kept Pauses") { model.clearTightenOverrides() }
                .disabled(kept == 0)
        } label: {
            Label(cuts > 0 ? "Tighten (\(cuts))" : "Tighten", systemImage: "arrow.right.and.line.vertical.and.arrow.left")
        }
        .help("Tighten: \(about)" + (cuts > 0 ? " \(cuts) applied; use Run Again, or Clear." : "")
              + (kept > 0 ? " \(kept) pause\(kept == 1 ? "" : "s") kept." : ""))
    }

    /// Find includes passes that work from the on-device transcript (false starts, repeats,
    /// flagged words, content) and Clicks, from the audio.
    private var findMenu: some View {
        let total = model.findCount
        let store = model.contentPass
        return Menu {
            passItems("False Starts", "arrow.uturn.backward", count: model.plan?.edits.filter { $0.kind == .falseStart && $0.proposal != nil }.count,
                      run: { model.detectRestarts(.falseStart) }, clear: { model.clearDetected(.falseStart) },
                      about: "finds abandoned starts that are restarted (\"we were, we decided\") in an on-device transcript (made once, about a minute). All are listed for review, none applied. Shown purple; cuts both tracks, or mutes one if the other host is talking.", passName: "Find False Starts")
            passItems("Repeats", "repeat", count: model.plan?.edits.filter { $0.kind == .repeatPhrase && $0.proposal != nil }.count,
                      run: { model.detectRestarts(.repeatPhrase) }, clear: { model.clearDetected(.repeatPhrase) },
                      about: "finds words said twice (\"the the\", \"I think, I think\") in an on-device transcript. Clear stumbles with pauses around them are applied, the rest listed for review. Shown pink; cuts both tracks, or mutes one if the other host is talking.", passName: "Find Repeats")
            passItems("Clicks", "waveform.path.ecg", count: model.clickCount, run: model.detectClicks, clear: model.clearClicks,
                      about: Self.clicksPass.about, doneWord: Self.clicksPass.doneWord, passName: "Find Clicks")
            passItems("Flagged Words", "flag", count: model.plan?.edits.filter { $0.kind == .flaggedWord && $0.proposal != nil }.count,
                      run: model.detectFlaggedWords, clear: model.clearFlaggedWords,
                      about: "flags words from your private list (Settings → Auto Edit → Flagged Words), and common swear words if turned on there, in the on-device transcript so you check each spot. Runs by itself once the transcript is ready. Nothing is muted unless you apply it. Shown crimson with a flag; a flag inside a false start or repeat says so.",
                      doneWord: "found", passName: "Find Flagged Words")
            passItems("Content", "text.badge.minus", count: model.contentCount, run: model.detectContent, clear: model.clearContent,
                      about: "finds long restarts (a sentence or so, a stumble, then the thought again), spoken edit cues from your list (Settings → Auto Edit → Edit Cues) and meta talk, in the on-device transcript. All are listed for review, none applied. Applying one mutes both tracks over it and the time stays; Tighten closes the gap. ▶ Across the cut plays it as if applied. Edits with join warnings show a warning triangle in the list.",
                      doneWord: "found", passName: "Find Content Edits")
            Divider()
            Toggle("Long Restarts", isOn: Binding(get: { store.longRestarts }, set: { store.longRestarts = $0 }))
            Toggle("Edit Cues" + (store.options.cuePhrases.isEmpty ? " (list empty)" : ""),
                   isOn: Binding(get: { store.editCues }, set: { store.editCues = $0 }))
            Toggle("Content Sections (meta talk)", isOn: Binding(get: { store.sections }, set: { store.sections = $0 }))
            Toggle("Crosstalk", isOn: Binding(get: { store.crosstalk }, set: { store.crosstalk = $0 }))
            Divider()
            Button(model.passTitle("Find All", whole: "Run All")) { model.detectAllFindPasses() }
            #if os(macOS)
            SettingsLink { Text("Settings…") }
            #endif
        } label: {
            Label(total > 0 ? "Find (\(total))" : "Find", systemImage: "magnifyingglass")
        }
        .disabled(model.plan == nil || passesLocked)
        .help("Find includes False Starts, Repeats, Flagged Words and Content from the on-device transcript, and Clicks from the audio, each with Run and Clear. Run All uses one transcript to run the four transcript passes; run Clicks on its own."
              + (total > 0 ? " \(total) found." : ""))
    }

    /// Chapters: suggest chapter starts on the edited timeline, add one at the playhead, clear suggestions.
    private var chaptersMenu: some View {
        let accepted = model.chapters.filter { $0.status == .accepted }.count
        let detected = model.chapters.contains { $0.isDetected }
        return Menu {
            Button(detected ? "Find Chapters Again" : "Find Chapters") { model.detectChapters() }
            Button("Add Chapter at Playhead") { model.addChapterAtPlayhead() }
            Button("Clear Suggestions") { model.clearChapters() }
                .disabled(!model.chapters.contains { $0.isDetected && $0.status != .accepted })
            Divider()
            notesItems
        } label: {
            Label(accepted > 0 ? "Chapters (\(accepted))" : "Chapters", systemImage: "list.bullet.rectangle")
        } primaryAction: { model.detectChapters() }
        .disabled(model.plan == nil || passesLocked)
        .help((model.chapterReviewStyle == .sidebar
               ? "Chapters: suggests chapter starts from the edited transcript. Tap a chapter to go to its start. Accept suggestions to include them in the export. Attach episode notes to get chapter title options."
               : "Chapters: suggests where chapters start, from the on-device transcript of the edit as it stands (cut words left out). Suggestions are dashed until you accept them (⌘↩) or reject them (⌥⌘⌫); ⌥⌘] / ⌥⌘[ step through them. Accepted chapters are written into the export, and Mix & Finish shows them in the chapter list. The menu also attaches the episode notes, whose topics are offered as chapter titles.")
              + (accepted > 0 ? " \(accepted) accepted." : ""))
    }

    // MARK: Header / footer

    private var header: some View {
        HStack(spacing: 12) {
            if model.trackURLs.count == 2 {
                trackControls(0, color: EditPalette.trackText(0), icon: "a.circle", mute: $model.muteA, solo: $model.soloA)
                trackControls(1, color: EditPalette.trackText(1), icon: "b.circle", mute: $model.muteB, solo: $model.soloB)
            }
            Spacer()
            Toggle(isOn: $model.showMutes) {
                Label("Mutes", systemImage: model.showMutes ? "eye" : "eye.slash")
            }
            .toggleStyle(.button).controlSize(.small)
            .focusable(false)
            .help("Muted spans (H). Off: the gray wash, muted waveform and mute outlines disappear, leaving only the audible waveform in each track.")
            Toggle(isOn: $model.showTightened) {
                Label("Tightened", systemImage: model.showTightened ? "eye" : "eye.slash")
            }
            .toggleStyle(.button).controlSize(.small)
            .focusable(false)   // header controls never take keyboard focus (it made them resize)
            .help("Tightened pauses (T). Off: edited timeline, pauses closed up (thin red line at each join), matching the export. On: original timeline with removed pauses striped.")
            Picker("Speed", selection: $model.playbackRate) {
                Text("1×").tag(1.0)
                Text("1.25×").tag(1.25)
                Text("1.5×").tag(1.5)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .focusable(false)
            .help("Playback speed (pitch preserved)")
            Text(MultitrackEditorModel.clock(model.displayPlayhead, tenths: true)).monospacedDigit().font(.title3)
                .help(model.collapsed ? "Playhead on the edited timeline" : "Playhead on the original timeline")
        }
        .lineLimit(1)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func trackControls(_ t: Int, color: Color, icon: String, mute: Binding<Bool>, solo: Binding<Bool>) -> some View {
        HStack(spacing: 4) {
            Label(model.trackURLs[t].lastPathComponent, systemImage: icon).foregroundStyle(color)
                .opacity(model.trackGains[t] == 0 ? 0.4 : 1)
        }
        .onChange(of: mute.wrappedValue) { model.updateSolo() }
        .onChange(of: solo.wrappedValue) { model.updateSolo() }
    }

    /// True while a pass runs, or while the Auto Edit or Find Chapters card is still up.
    private var passesLocked: Bool { model.isBusy || model.autoEditRun != nil || model.chapterFindRun != nil || model.showsShortcuts }

    private var footer: some View {
        HStack {
            if model.plan != nil {
                timeReadout("Total time", model.duration, help: "Length of the raw tracks")
                timeReadout("Edited time", model.editedDuration, help: "Length after removed pauses and cuts")
                    .padding(.trailing, 12)
            }
            if case .busy(let label) = model.status, model.autoEditRun == nil, model.chapterFindRun == nil {
                // A fixed side keeps the indeterminate spinner from adopting the window width
                // and stretching this row until the header and overview are squeezed out.
                ProgressView().controlSize(.small).frame(width: 16, height: 16)
                Text(label)
            } else if case .failed(let message) = model.status {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.red)
                Text(message).foregroundStyle(.red).lineLimit(2)
            }
            if let caption = model.pointerCaption {
                Text(caption).foregroundStyle(.secondary).monospacedDigit()
            }
            if let progress = model.notesProgress {
                ProgressView().controlSize(.small).frame(width: 16, height: 16)
                Text(progress).foregroundStyle(.secondary)
            }
            ForEach([model.playbackError, model.reviewSaveError, model.notesError].compactMap { $0 }, id: \.self) { message in
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red).lineLimit(2)
            }
            if model.backgroundTranscribing, !model.isBusy {
                Text("· Transcribing in the background…").foregroundStyle(.tertiary)
                    .help("Both tracks are being transcribed on this Mac for False Starts, Repeats and Chapters. Keep editing; those passes wait only if it isn't done yet.")
            }
            Spacer()
            if model.plan != nil {
                Button { model.zoom(by: 0.5) } label: { Image(systemName: "minus.magnifyingglass") }.buttonStyle(.borderless)
                Button { model.zoom(by: 2) } label: { Image(systemName: "plus.magnifyingglass") }.buttonStyle(.borderless)
                Button("Fit") { model.zoomToFit() }.buttonStyle(.borderless)
            }
        }
        .font(.callout)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private func timeReadout(_ title: String, _ seconds: Double, help: String) -> some View {
        HStack(spacing: 4) {
            Text(title + ":").foregroundStyle(.secondary)
            Text(MultitrackEditorModel.clock(seconds)).monospacedDigit()
        }
        .help(help)
        .fixedSize()
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform").font(.system(size: 44)).foregroundStyle(.secondary)
            Text("Import both hosts' raw tracks").font(.title3)
            Text("They open unedited. Then use Auto Edit, or the Clean Up and Find menus in the toolbar, in any order, and review each edit.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
            #if os(macOS)
            Button("Import Tracks…") { importTracks() }.keyboardShortcut(.defaultAction)
                .disabled(model.isBusy)
            #endif
            if case .busy(let label) = model.status { ProgressView(label) }
            if case .failed(let message) = model.status { Text(message).foregroundStyle(.red) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    #if os(macOS)
    // MARK: Keyboard

    struct KeyMonitor: NSViewRepresentable {
        let handleKey: (NSEvent) -> Bool

        func makeNSView(context: Context) -> MonitorView {
            let view = MonitorView()
            view.handleKey = handleKey
            return view
        }

        func updateNSView(_ view: MonitorView, context: Context) {
            view.handleKey = handleKey
        }

        static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
            view.stopMonitoring()
        }

        final class MonitorView: NSView {
            var handleKey: ((NSEvent) -> Bool)?
            private var monitor: Any?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if window == nil {
                    stopMonitoring()
                } else if monitor == nil {
                    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                        let consumed = MainActor.assumeIsolated {
                            self?.dispatch(event, from: event.window) ?? false
                        }
                        return consumed ? nil : event
                    }
                }
            }

            func stopMonitoring() {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
            }

            func dispatch(_ event: NSEvent, from sourceWindow: NSWindow?) -> Bool {
                guard let window, sourceWindow === window else { return false }
                return handleKey?(event) ?? false
            }
        }
    }

    /// A results card is showing a pass that has not finished. Escape and Return do not dismiss it.
    private var overlayPassIsWorking: Bool {
        if let run = model.autoEditRun, case .working = run.phase { return true }
        if let run = model.chapterFindRun, case .working = run.phase { return true }
        return false
    }

    /// The editor stroke for a key-down event. Space, the arrows, Return/Enter,
    /// Delete/Forward Delete and Escape are known by key code.
    static func keyStroke(_ event: NSEvent) -> EditorKeyStroke {
        let keys: [UInt16: EditorKeyStroke.Key] = [49: .space, 125: .down, 126: .up, 123: .left, 124: .right,
                                                   36: .return, 76: .return, 51: .delete, 117: .delete, 53: .escape]
        let flags = event.modifierFlags
        return EditorKeyStroke(key: keys[event.keyCode], characters: event.characters ?? "",
                               charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
                               command: flags.contains(.command), option: flags.contains(.option),
                               control: flags.contains(.control), shift: flags.contains(.shift))
    }

    /// True when the event was an editor shortcut (consumed).
    private func handleKey(_ event: NSEvent) -> Bool {
        guard model.plan != nil, let window = event.window, window.isKeyWindow,
              window.attachedSheet == nil else { return false }
        let overlayShowing = model.autoEditRun != nil || model.chapterFindRun != nil
        // Leave typing in editor text fields to AppKit. A showing results card takes keys first.
        guard let action = EditorKeyMap.action(for: Self.keyStroke(event), overlayShowing: overlayShowing,
                                               overlayWorking: overlayPassIsWorking,
                                               shortcutsShowing: model.showsShortcuts) else { return false }
        // Leave typing in a text field to AppKit. The shortcuts card's filter field is one, but the
        // map still closes the card on ⌘K and Esc there.
        if !overlayShowing, window.firstResponder is NSText, action != .toggleShortcuts, action != .dismissShortcuts {
            return false
        }
        return model.perform(action)
    }

    #endif

    /// Episode notes, in the Chapters menu: attach (or replace) a notes document, show its topics, fetch article titles.
    @ViewBuilder private var notesItems: some View {
        Button(model.notes == nil ? "Attach Notes…" : "Replace Notes…") { model.chooseNotesFile() }
            .help("Attach the show's notes document (a Google Doc downloaded as Markdown, .docx, .html, .rtf or .txt), or drop it on the editor. Its topics are matched to chapters by what is said in them, and offered as chapter titles and links. The file itself is never changed.")
        #if os(iOS)
        LocalNotesMenuSection { model.attachPickedNotes(from: $0) }
        #endif
        if let notes = model.notes {
            Button(model.showsNotesPanel ? "Show Edit List" : "Show Notes (\(notes.topics.count))") { model.showsNotesPanel.toggle() }
            Button("Match Topics to Chapters Again") { model.matchTopicsNow(force: true) }
                .disabled(model.chapters.isEmpty)
            Button(model.fetchingArticleTitles ? "Fetching Article Titles…" : "Fetch Article Titles") { model.fetchArticleTitles(refetch: true) }
                .disabled(model.fetchingArticleTitles)
            Button("Remove Notes") { model.removeNotes() }
        }
    }

    /// A notes file dropped on the editor (audio files are left to the start screen).
    private func dropNotes(_ providers: [NSItemProvider]) -> Bool {
        guard !model.isBusy, model.plan != nil, let p = providers.first else { return false }
        _ = p.loadObject(ofClass: URL.self) { url, _ in
            guard let url, MultitrackEditorModel.isNotesFile(url) else { return }
            DispatchQueue.main.async { model.attachPickedNotes(from: url) }
        }
        return true
    }

    #if os(macOS)
    // MARK: Files

    private func importTracks() {
        guard !model.isBusy else { return }
        var urls: [URL] = []
        for title in ["Choose Track A (first host)", "Choose Track B (second host)"] {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.mp3, .wav, .aiff, .mpeg4Audio]
            panel.allowsMultipleSelection = urls.isEmpty
            panel.message = urls.isEmpty ? "Select one track, or both tracks (A first)." : ""
            panel.title = title
            guard panel.runModal() == .OK else { return }
            urls += panel.urls
            if urls.count >= 2 { break }
        }
        model.importTracks(Workspace.ordered(Array(urls.prefix(2))))
    }

    private func exportTracks() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Export"
        panel.title = "Export Edited Tracks"
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        model.export(.twoTracks(directory: directory)) { report in
            NSWorkspace.shared.activateFileViewerSelecting(report.files.map { URL(fileURLWithPath: $0) })
        }
    }

    private func mixAndOpen() {
        // the 32-bit mix is a working file: keep it out of the episode folder (and cloud sync);
        // Encode to MP3 offers the episode folder for the MP3
        let name = ShowDefaultsStore.shared.mixName(forTracks: model.trackURLs)
        let url = (try? MixCache.url(forName: name))
            ?? FileManager.default.temporaryDirectory.appendingPathComponent(name).appendingPathExtension("wav")
        if let folder = model.trackURLs.first?.deletingLastPathComponent() { MixCache.remember(mix: url, episodeFolder: folder) }
        // the previous mix's sidecar (rewritten by the export): what the editor said last time
        let previous = try? ChapterSidecar.read(ChapterSidecar.url(forMix: url))
        if let review = model.reviewFileName { MixOrigin.record(file: url, review: review) }
        model.export(.mix(url: url)) { _ in openInEditor(url, previous) }
    }
    #endif
}

/// A drag that starts more across than up or down swipes the row. Right is Yes and left is No, as Y and N.
enum EditRowSwipe: Equatable {
    case scroll, swipe

    /// Horizontal distance in points that gives a verdict unless the release is a fast reversal.
    /// The hint's icon shows in full by then at the default text size.
    static let commitDistance: CGFloat = 56
    /// A flick gives a verdict from this distance, at `flickSpeed` or faster.
    static let flickDistance: CGFloat = 24
    /// Horizontal points per second at release. This fast along the travel is a flick.
    /// This fast against the travel takes the swipe back.
    static let flickSpeed: CGFloat = 500
    /// The hint's icon-to-verb spacing and its inset from the row's edge.
    static let hintSpacing: CGFloat = 4
    static let hintPadding: CGFloat = 8

    /// Read once before the row pan begins. A swipe travels farther across than up or down and
    /// has at least as much horizontal as vertical speed.
    static func read(_ translation: CGSize, velocity: CGSize) -> EditRowSwipe {
        let across = abs(translation.width) > abs(translation.height)
        return across && abs(velocity.width) >= abs(velocity.height) ? .swipe : .scroll
    }

    /// Yes to the right, No to the left. Nil if the drag is short and not a flick, is released
    /// fast against its travel, or ends at least as far up or down as across.
    func verdict(_ translation: CGSize, velocity: CGSize = .zero) -> Bool? {
        let distance = abs(translation.width)
        guard self == .swipe, distance > abs(translation.height) else { return nil }
        let speed = translation.width > 0 ? velocity.width : -velocity.width
        guard speed > -Self.flickSpeed else { return nil }
        guard distance >= Self.commitDistance
                || (distance >= Self.flickDistance && speed >= Self.flickSpeed) else { return nil }
        return translation.width > 0
    }

    /// Select the row so it stays listed until the verdict advances to the next edit.
    @MainActor @discardableResult
    func commit(_ translation: CGSize, velocity: CGSize, edit id: UUID, in model: MultitrackEditorModel) -> Bool? {
        guard model.acceptsTouchVerdict, let isFiller = verdict(translation, velocity: velocity) else { return nil }
        if model.selectedEditID != id { model.selectedEditID = id }
        model.judge(id, isFiller: isFiller)
        return isFiller
    }

    /// The verbs of the detail panel's Y and N buttons for this edit.
    static func verbs(for edit: ReviewEdit) -> (yes: String, no: String) {
        if edit.kind == .flaggedWord { return ("Mute", "Fine") }
        if [.falseStart, .repeatPhrase, .restart, .editCue, .contentTrim].contains(edit.kind) { return ("Remove", "Keep") }
        if edit.kind == .pop && edit.isDetectedClick { return ("Mute Click", "Keep Audio") }
        return ("Filler", "Not a Filler")
    }
}

#if os(iOS)
/// The verdict hint a swipe uncovers. The icon sits at the row's outer edge so it shows first.
/// The verb is cut off where the moved row begins.
struct EditRowSwipeHint: View {
    let verb: String
    let yes: Bool
    let width: CGFloat

    var body: some View {
        HStack(spacing: EditRowSwipe.hintSpacing) {
            if yes { Image(systemName: "checkmark") }
            Text(verb)
            if !yes { Image(systemName: "xmark") }
        }
        .font(.caption.weight(.semibold)).lineLimit(1).fixedSize()
        .padding(.horizontal, EditRowSwipe.hintPadding)
        .frame(width: width, alignment: yes ? .leading : .trailing)
        .frame(maxHeight: .infinity)
        .clipped()
    }
}
#endif

/// Right-hand list of chapters and individual edits with kind filters.
struct EditListView: View {
    @Bindable var model: MultitrackEditorModel
    /// The edit row the edits list is easing toward while audio plays.
    @State private var followedEditScroll: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    private struct RowSwipe: Equatable {
        var id: UUID
        var translation: CGSize
    }
    @State private var rowSwipe: RowSwipe?
    @Environment(\.dynamicTypeSize) private var chapterTypeSize
    @ScaledMetric(relativeTo: .caption) private var chapterRowTextHeight: CGFloat = 52
    @ScaledMetric(relativeTo: .body) private var chapterFieldTextHeight: CGFloat = 21
    @State private var chapterRowHeights: [UUID: ChapterRowLayout.Measurement] = [:]
    @State private var chapterFieldHeight: CGFloat = 0

    struct ChapterRowLayout {
        struct Content: Equatable, Sendable {
            let time: String
            let score: Float?
            let title: String
            let topic: String?
            let confidence: Float?
        }

        struct Measurement: Equatable, Sendable {
            let width: CGFloat
            let typeSize: DynamicTypeSize
            let content: Content
            let height: CGFloat
        }

        let width: CGFloat
        let typeSize: DynamicTypeSize
        let rows: [UUID: Content]

        /// Offscreen rows contribute only if their last measurement matches the current layout.
        func validHeights(_ measurements: [UUID: Measurement]) -> [UUID: CGFloat] {
            measurements.filter {
                $0.value.width == width && $0.value.typeSize == typeSize && $0.value.content == rows[$0.key]
            }.mapValues { $0.height }
        }
    }

    /// Fit the chrome into the space left after reserving the compact chapter header.
    private struct ChapterInspectorLayout: Layout {
        let minimumContentHeight: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            if let width = proposal.width, width.isFinite, let height = proposal.height, height.isFinite {
                return CGSize(width: width, height: height)
            }
            let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
                ?? max(subviews[0].sizeThatFits(.unspecified).width, subviews[1].sizeThatFits(.unspecified).width)
            let height = proposal.height.flatMap { $0.isFinite ? $0 : nil }
                ?? subviews[0].sizeThatFits(.init(width: width, height: nil)).height + minimumContentHeight
            return CGSize(width: width, height: height)
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            let available = max(0, bounds.height - minimumContentHeight)
            let chromeHeight = min(available, subviews[0].sizeThatFits(.init(width: bounds.width, height: available)).height)
            subviews[0].place(at: bounds.origin, anchor: .topLeading,
                              proposal: .init(width: bounds.width, height: chromeHeight))
            subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + chromeHeight), anchor: .topLeading,
                              proposal: .init(width: bounds.width, height: bounds.height - chromeHeight))
        }
    }
    #endif

    var body: some View {
        #if os(iOS)
        let keepsHeader = model.inspectorTab == .chapters && detailChapter != nil
        let layout = keepsHeader
            ? AnyLayout(ChapterInspectorLayout(minimumContentHeight: ChapterPanel.compactHeaderReserve + 1))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
        layout {
            if keepsHeader {
                ViewThatFits(in: .vertical) {
                    inspectorChrome.fixedSize(horizontal: false, vertical: true)
                    inspectorTabBar.fixedSize(horizontal: false, vertical: true)
                    Color.clear.frame(height: 0)
                }
                .clipped()
            } else {
                inspectorChrome
            }
            inspectorContent
        }
        #else
        VStack(alignment: .leading, spacing: 0) {
            inspectorTabBar
            inspectorContent
        }
        #endif
    }

    #if os(iOS)
    private var inspectorChrome: some View {
        VStack(alignment: .leading, spacing: 0) {
            inspectorTabBar
            if model.inspectorTab == .chapters { chapterSummary }
        }
    }
    #endif

    @ViewBuilder private var inspectorContent: some View {
        switch model.inspectorTab {
        case .notes:
            if let notes = model.notes { NotesPanel(notes: notes, model: model) } else { editList }
        case .chapters:
            chaptersTab
        case .edits:
            editList
        }
    }

    /// Edits | Chapters | Notes: equal-width segments across the column, each with a count under its name.
    private var inspectorTabBar: some View {
        HStack(spacing: 2) {
            let edits = model.plan?.edits ?? []
            let checkedEdits = edits.filter(\.isEnabled).count
            tabButton(.edits, title: "Edits", label: "\(checkedEdits) checked, \(edits.count - checkedEdits) unchecked") {
                checkCounts(checked: checkedEdits, unchecked: edits.count - checkedEdits)
            }
            let checkedChapters = model.chapters.filter { $0.status == .accepted }.count
            tabButton(.chapters, title: "Chapters", label: "\(checkedChapters) accepted, \(model.chapters.count - checkedChapters) not accepted") {
                checkCounts(checked: checkedChapters, unchecked: model.chapters.count - checkedChapters)
            }
            if let notes = model.notes {
                tabButton(.notes, title: "Notes", label: "\(notes.topics.count) topics") {
                    Text("\(notes.topics.count) topics")
                }
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.08)))
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar")
    }

    /// Solid square for checked, dashed square for unchecked: the same pair for edits and chapters.
    private func checkCounts(checked: Int, unchecked: Int) -> some View {
        HStack(spacing: 8) {
            Label("\(checked)", systemImage: "square.fill")
            Label("\(unchecked)", systemImage: "square.dashed")
        }
        .labelStyle(.titleAndIcon)
    }

    private func tabButton<Detail: View>(_ tab: MultitrackEditorModel.InspectorTab, title: String, label: String,
                                         @ViewBuilder detail: () -> Detail) -> some View {
        let on = model.inspectorTab == tab
        return Button { model.inspectorTab = tab } label: {
            VStack(spacing: 1) {
                Text(title).font(.callout.weight(.semibold))
                detail().font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(on ? Color(platformColor: .platformWindowBackground) : .clear)
                .shadow(color: .black.opacity(on ? 0.18 : 0), radius: 1, y: 0.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(label)")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private var editList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ChipWrap(spacing: 6, lineSpacing: 6) {
                chip("All", color: .gray, on: model.showsAllKinds) { model.showAllKinds() }
                    .help("Show every kind of edit")
                ForEach(ReviewEdit.Kind.allCases, id: \.self) { kind in
                    let on = model.kindFilter.contains(kind)
                    let name = kind.plural.lowercased()
                    chip(kind.plural, color: EditPalette.color(kind), on: on) {
                        model.clickKindChip(kind, solo: PlatformModifiers.optionIsDown)
                    }
                    .help("Show or hide \(name). Option-click to show only \(name). Option-click again to show every kind.")
                    .contextMenu {
                        Button("Show Only \(kind.plural)") { model.showOnlyKind(kind) }
                        Button("Show All") { model.showAllKinds() }
                            .disabled(model.showsAllKinds)
                    }
                }
            }
            // Take the sidebar's width. Without this, SwiftUI asks for an ideal
            // width and the chips stay on one row that runs off the right edge.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            ChipWrap(spacing: 10, lineSpacing: 4) {
                Toggle("Show skipped", isOn: $model.showDisabled)
                if model.alreadySilentCount > 0 {
                    Toggle("Show already silent (\(model.alreadySilentCount))", isOn: $model.showAlreadySilent)
                        .help("Detections that Remove Silence already mutes (at least 90% inside a silence). Hidden because they change nothing you can hear.")
                }
                Toggle("Hide reviewed (\(model.listReviewProgress.reviewed))", isOn: $model.hideReviewed)
                    .help("Hide edits you have already accepted, skipped or adjusted (the ✓ and ✗ rows). The selected edit stays until you move off it. This filter applies only to the Edits list.")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .controlSize(.small).padding(.horizontal, 8)
            Divider().padding(.top, 6)
            editPane
            Divider()
            detailScroller
        }
    }

    /// What is still to review in the Chapters tab.
    private var chapterSummary: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                let accepted = model.chapters.filter { $0.status == .accepted }.count
                Text("\(accepted) accepted · \(model.pendingChapterCount) suggested")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button("Accept All") { model.acceptAllPendingChapters() }
                    .controlSize(.small)
                    .disabled(model.pendingChapterCount == 0 || model.isBusy)
                    .help("Accept every suggested chapter that is still waiting for a decision")
            }
            .padding(8)
            if case .finished(let report) = model.chapterFindSidebarPhase, report.pendingCount == 0 {
                Text(report.message)
                    .font(.caption).foregroundStyle(.secondary)
                    .padding([.horizontal, .bottom], 8)
            } else if case .failed(let message) = model.chapterFindSidebarPhase {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.red)
                    .padding([.horizontal, .bottom], 8)
            }
            Divider()
        }
    }

    /// The chapter list and the selection's panel.
    private var chaptersTab: some View {
        VStack(alignment: .leading, spacing: 0) {
            #if os(iOS)
            GeometryReader { geometry in
                let height = max(0, geometry.size.height - 1)
                let showsChapter = detailChapter != nil
                let rows = Dictionary(model.chapters.map { ($0.id, chapterRowContent(for: $0)) }, uniquingKeysWith: { first, _ in first })
                let layout = ChapterRowLayout(width: geometry.size.width, typeSize: chapterTypeSize, rows: rows)
                let measuredRows = layout.validHeights(chapterRowHeights)
                let rowHeight = max(chapterRowTextHeight, measuredRows.values.max() ?? 0)
                // Include list row insets and the inset list's margins.
                let listReserve = 2 * max(44, rowHeight + 16) + 24
                let fieldMinimum = max(44, chapterFieldTextHeight + 16, chapterFieldHeight) + 16
                // Reserve a pinned decision header and a scrollable field before reserving list rows.
                let detailMinimum = min(height, fieldMinimum + ChapterPanel.compactHeaderReserve)
                let reservedListHeight = min(listReserve, height - detailMinimum)
                let detailHeight = min(height - reservedListHeight, max(detailMinimum, height * 0.6))
                VStack(spacing: 0) {
                    chapterPane(width: layout.width)
                        .frame(height: showsChapter ? height - detailHeight : nil)
                        .clipped()
                        .chapterDetailFrame("list")
                    Divider()
                    detailScroller
                        .frame(height: showsChapter ? detailHeight : nil)
                        .clipped()
                        .chapterDetailFrame("panel")
                }
                .onChange(of: Set(rows.keys)) { _, ids in
                    chapterRowHeights = chapterRowHeights.filter { ids.contains($0.key) }
                }
            }
            #else
            chapterSummary
            chapterPane()
            Divider()
            detailScroller
            #endif
        }
    }

    #if os(iOS)
    private func chapterRowContent(for mark: ChapterMark) -> ChapterRowLayout.Content {
        ChapterRowLayout.Content(time: MultitrackEditorModel.clock(model.displayTime(mark), tenths: true),
            score: mark.score, title: model.fallbackTitle(for: mark) ?? mark.displayTitle,
            topic: model.topic(for: mark)?.heading, confidence: mark.topicSource == "user" ? nil : mark.matchConfidence)
    }

    /// Match the precedence in detailPanel when deciding whether to give a chapter
    /// its own scrolling layout. A waveform range can coexist with a selected chapter.
    private var detailChapter: ChapterMark? {
        guard model.rangeSelection == nil, model.selectedMove == nil, model.selectedGap == nil,
              model.selectedTightenCut == nil, model.selectedEdit == nil else { return nil }
        if let id = model.selectedTightenOverrideID,
           model.plan?.tightenOverrides.contains(where: { $0.id == id }) == true { return nil }
        return model.selectedChapter
    }
    #endif

    @ViewBuilder private var detailScroller: some View {
        #if os(iOS)
        if let chapter = detailChapter {
            ChapterPanel(mark: chapter, model: model, onFieldHeight: { chapterFieldHeight = $0 }).id(chapter.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            standardDetailScroller
        }
        #else
        standardDetailScroller
        #endif
    }

    private var standardDetailScroller: some View {
        VStack(spacing: 0) {
            // The detail panel scrolls inside a bounded height. Unbounded, a tall panel
            // (a chapter with notes attached) set the inspector's minimum height above the
            // window's, which pushed the editor out of the window and crashed on sidebar toggle.
            ScrollView(.vertical) {
                detailPanel.frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: Self.detailPanelMaxHeight)
            .fixedSize(horizontal: false, vertical: true)   // short panels keep their own height
        }
    }

    /// Tallest the selection detail panel gets before it scrolls.
    static let detailPanelMaxHeight: CGFloat = 320

    /// Details for the current selection (range, move, gap, pause, edit or chapter).
    @ViewBuilder private var detailPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let sel = model.rangeSelection {
                selectionPanel(sel)
            } else if let m = model.selectedMove {
                movePanel(m)
            } else if let g = model.selectedGap {
                gapPanel(g)
            } else if let cut = model.selectedTightenCut {
                tightenCutPanel(cut)
            } else if let id = model.selectedTightenOverrideID,
                      let kept = model.plan?.tightenOverrides.first(where: { $0.id == id }) {
                tightenOverridePanel(kept)
            } else if let e = model.selectedEdit {
                selectedPanel(e)
            } else if let c = model.selectedChapter {
                ChapterPanel(mark: c, model: model).id(c.id)
            } else {
                #if os(iOS)
                if model.inspectorTab == .chapters {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Select a chapter.").foregroundStyle(.secondary)
                        Button { model.addChapterAtPlayhead() } label: {
                            Text("Add Chapter at Playhead").frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.isBusy)
                    }
                    .padding(8)
                } else {
                    emptyEditDetail
                }
                #else
                emptyEditDetail
                #endif
            }
        }
    }

    private var emptyEditDetail: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Select an edit. To remove something that wasn't found, drag across it on a track, then press F (missed filler), M (mute) or X (cut).")
                .font(.caption).foregroundStyle(.secondary)
            Button(model.chapterReviewStyle == .sidebar ? "Add Chapter at Playhead" : "Add Chapter at Playhead (⌘N)") { model.addChapterAtPlayhead() }.controlSize(.small)
                .disabled(model.isBusy)
        }
        .padding(8)
    }

    /// The chapter list: it fills the Chapters tab and scrolls inside itself.
    private func chapterPane(width: CGFloat = 0) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { proxy in
                List(selection: model.chapterReviewStyle == .card ? chapterSelection : nil) {
                    if model.chapters.isEmpty {
                        Text("No chapters")
                            .font(.caption).foregroundStyle(.tertiary)
                    } else {
                        ForEach(model.chapters) { c in
                            #if os(iOS)
                            let content = chapterRowContent(for: c)
                            let typeSize = chapterTypeSize
                            #endif
                            ChapterRow(mark: c, model: model)
                                #if os(iOS)
                                .onGeometryChange(for: ChapterRowLayout.Measurement.self) {
                                    ChapterRowLayout.Measurement(width: width, typeSize: typeSize, content: content, height: $0.size.height)
                                } action: {
                                    chapterRowHeights[c.id] = $0
                                }
                                #endif
                                .tag(c.id).id(c.id)
                        }
                    }
                }
                .listStyle(.inset)
                .platformDeleteCommand { if let id = model.selectedChapterID { model.deleteChapter(id) } }
                .onChange(of: model.selectedChapterID) { _, id in
                    guard let id else { return }
                    scrollIntoView(id, proxy) { model.selectedChapterID == id }
                }
                .onChange(of: model.playbackRevealID, initial: true) { _, id in
                    guard let id, model.chapters.contains(where: { $0.id == id }) else { return }
                    scrollIntoView(id, proxy) { model.playbackRevealID == id }
                }
            }
        }
    }

    /// Edits scroll on their own. While audio plays, the row at the playhead eases
    /// up so its timestamp stays in view.
    private var editPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Edits")
                Spacer(minLength: 4)
                if model.hideReviewed {
                    Text("\(model.listReviewProgress.left) left to review").monospacedDigit()
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.top, 4)
            GeometryReader { geo in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if model.visibleEdits.isEmpty {
                            Text("No edits")
                                .font(.caption).foregroundStyle(.tertiary)
                                .padding(8)
                        } else {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(model.visibleEdits) { edit in
                                    VStack(spacing: 0) {
                                        editScrollRow(edit)
                                        Divider().padding(.leading, 36)
                                    }
                                    .id(edit.id)
                                }
                            }
                            .scrollTargetLayout()
                        }
                        // Room under the last row so it can sit up with the playhead.
                        Color.clear.frame(height: max(0, geo.size.height * 0.72))
                    }
                }
                .scrollPosition(id: $followedEditScroll, anchor: UnitPoint(x: 0.5, y: 0.22))
                .onChange(of: model.playbackRevealID, initial: true) { _, id in
                    // A timeline click while playing also changes this id. Easing
                    // across the rows in between collapses the editor chrome.
                    let jump = model.consumeTimelineSeekJump()
                    guard let id, model.visibleEdits.contains(where: { $0.id == id }) else { return }
                    scrollEdit(id, slowly: !jump) { model.playbackRevealID == id }
                }
                .onChange(of: model.editRevealRevision) { _, revision in
                    guard let id = model.selectedEditID else { return }
                    scrollEdit(id, slowly: false) { model.editRevealRevision == revision && model.selectedEditID == id }
                }
                .onChange(of: model.pausedPlayheadRevision, initial: true) { _, revision in
                    // While audio plays, the playback target above owns the scroll.
                    // This initial pass only matters when the list is recreated paused.
                    guard !model.isPlaying else { return }
                    guard let id = model.playheadEditID, model.visibleEdits.contains(where: { $0.id == id }) else { return }
                    scrollEdit(id, slowly: false) { model.pausedPlayheadRevision == revision && model.playheadEditID == id && !model.isPlaying }
                }
            }
        }
    }

    private func editScrollRow(_ edit: ReviewEdit) -> some View {
        let warningHelp = MultitrackEditorModel.joinWarningHelp(edit)
        let row = EditRow(edit: edit, model: model, warningHelp: warningHelp)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(model.selectedEditID == edit.id ? Color.accentColor.opacity(0.16) : Color.clear)
            )
            .overlay {
                // Leave the checkbox's hit area alone. A click selects; a click on the
                // row that is already selected still jumps and plays. A double-click
                // replays once, unless that first click already played it.
                HStack(spacing: 0) {
                    Color.clear.frame(width: 36).allowsHitTesting(false)
                    let clickArea = Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { model.replayFromDoubleClick(edit.id) }
                        .simultaneousGesture(TapGesture().onEnded {
                            let down = Date()
                            if model.selectedEditID == edit.id {
                                model.clickEditRow(edit.id, pressedAt: down)
                            } else {
                                model.select(edit.id, audition: true)
                                model.noteListSelection(edit.id)
                            }
                        })
                    if let warningHelp {
                        clickArea.help(warningHelp)
                    } else {
                        clickArea
                    }
                }
            }
        #if os(iOS)
        return swipeToJudge(row, edit)
        #else
        return row
        #endif
    }

    #if os(iOS)
    /// Slide the row over its verdict hint. A release that gives no verdict springs back.
    private func swipeToJudge(_ row: some View, _ edit: ReviewEdit) -> some View {
        let moved = rowSwipe?.id == edit.id ? rowSwipe?.translation ?? .zero : .zero
        let dx = moved.width
        let yes = dx > 0
        let verbs = EditRowSwipe.verbs(for: edit)
        let tint: Color = yes ? .green : .orange
        return row
            .offset(x: dx)
            .background {
                if dx != 0 {
                    HStack(spacing: 0) {
                        if !yes { Spacer(minLength: 0) }
                        EditRowSwipeHint(verb: yes ? verbs.yes : verbs.no, yes: yes, width: abs(dx))
                            .foregroundStyle(tint)
                        if yes { Spacer(minLength: 0) }
                    }
                    .background(tint.opacity(EditRowSwipe.swipe.verdict(moved) != nil ? 0.35 : 0.15))
                    // Gone at release, so the row's text does not slide back over the verb.
                    .transition(.identity)
                }
            }
            .gesture(EditRowSwipePan(
                canBegin: { model.acceptsTouchVerdict },
                changed: { translation in
                    let next = RowSwipe(id: edit.id, translation: translation)
                    if next != rowSwipe { rowSwipe = next }
                },
                ended: { translation, velocity, released in
                    guard rowSwipe?.id == edit.id else { return }
                    withAnimation(reduceMotion ? nil : .snappy) { rowSwipe = nil }
                    if released { EditRowSwipe.swipe.commit(translation, velocity: velocity, edit: edit.id, in: model) }
                }))
    }
    #endif

    private var chapterSelection: Binding<UUID?> {
        Binding {
            model.selectedChapterID
        }         set: { id in
            guard let id else { return }
            model.tapChapterRow(id)
        }
    }

    /// Defer until the next main-queue turn so the list can lay out a newly inserted row.
    private func scrollIntoView(_ id: UUID, _ proxy: ScrollViewProxy, ifCurrent isCurrent: @escaping () -> Bool) {
        DispatchQueue.main.async {
            if isCurrent() { proxy.scrollTo(id) }
        }
    }

    /// Ease the current edit up into view while playing. A click jumps there.
    private func scrollEdit(_ id: UUID, slowly: Bool, ifCurrent isCurrent: @escaping () -> Bool) {
        DispatchQueue.main.async {
            guard isCurrent() else { return }
            if slowly && !reduceMotion {
                withAnimation(.easeInOut(duration: 1.5)) { followedEditScroll = id }
            } else {
                followedEditScroll = id
            }
        }
    }

    private func chip(_ title: String, color: Color, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.caption)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(color.opacity(on ? 0.3 : 0.08)))
        }
        .buttonStyle(.plain)
    }

    private func selectionPanel(_ sel: MultitrackEditorModel.RangeSelection) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Selection · \(sel.track.map { $0 == 0 ? "track A" : "track B" } ?? "both tracks") · \(String(format: "%.2f s", sel.end - sel.start))")
                .font(.headline)
            HStack {
                Button("Missed Filler (F)") { model.addManual(cut: false, kind: .filler) }
                Menu("Mute as…") {
                    ForEach(MultitrackEditorModel.muteAsKinds, id: \.self) { kind in
                        let key = MultitrackEditorModel.muteAsKeys[kind, default: ""].uppercased()
                        Button(kind == .manual ? "Other (M)" : "\(kind.title) (⌥\(key))") {
                            model.addManual(cut: false, kind: kind)
                        }
                    }
                } primaryAction: { model.addManual(cut: false) }
                .help("Mute this range and say what it is (click: Other; arrow: choose Noise, Cough/sneeze, Pop, …). A both-track selection mutes A and B. Keys: ⌥F Filler, ⌥N Noise, ⌥C Cough/sneeze, ⌥P Pop, ⌥M Other.")
                Button("Cut (X)") { model.addManual(cut: true) }
            }
            Text("Saved as a label: a missed filler teaches the model what it should have found. Cuts can be typed as False start or Repeat after adding.")
                .font(.caption).foregroundStyle(.secondary)
            if sel.track != nil {
                Divider()
                HStack {
                    Button("Untangle (U)") { model.untangleSelection() }
                        .help("This phrase talks over the other host: play it right after they finish (inserts room and moves it there)")
                    Button("Insert Room (G)") { model.insertGap() }
                        .help("Insert this much silence in both tracks at the playhead")
                }
                Text("Or drag the selection left or right to move this audio.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
        .disabled(model.isBusy)
        .padding(8)
        #if os(iOS)
        .chapterDetailFrame("range")
        #endif
    }

    private func movePanel(_ m: Move) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Moved audio · track \(m.track == 0 ? "A" : "B")").font(.headline)
                Spacer()
                Button(role: .destructive) { model.deleteMove(m.id) } label: { Image(systemName: "trash") }
                    .help("Put it back where it was")
                    .disabled(model.isBusy)
            }
            Text(String(format: "%.2f s, from %@", model.seconds(m.lengthFrames),
                        MultitrackEditorModel.clock(model.displayTime(model.seconds(m.startFrame)), tenths: true)))
            HStack {
                Button("Play (P)") { model.auditionMove(m) }
                Button("◀︎ 0.1 s") { if let p = model.plan { model.setMoveDestination(m.id, toOutput: p.destination(m) - model.frame(0.1), commit: true) } }
                    .disabled(model.isBusy)
                Button("0.1 s ▶︎") { if let p = model.plan { model.setMoveDestination(m.id, toOutput: p.destination(m) + model.frame(0.1), commit: true) } }
                    .disabled(model.isBusy)
            }
            Text("Drag the clip to reposition it. Delete puts it back.").font(.caption).foregroundStyle(.secondary)
        }
        .controlSize(.small)
        .padding(8)
    }

    private func tightenCutPanel(_ c: Cut) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Tightened pause").font(.headline)
            HStack {
                Text("\(MultitrackEditorModel.clock(model.displayTime(model.seconds(c.startFrame)), tenths: true)) – \(MultitrackEditorModel.clock(model.displayTime(model.seconds(c.endFrame)), tenths: true))")
                    .monospacedDigit()
                Text(String(format: "%.2f s", model.seconds(c.endFrame - c.startFrame))).foregroundStyle(.secondary)
            }
            Button("Restore Pause (R)") { model.restoreTightenCut(c) }
                .disabled(model.isBusy)
            Text("Puts this quiet stretch back, including anything Tighten clipped. The other tightened pauses stay. A later Tighten leaves this one alone until you allow it again.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .controlSize(.small)
        .padding(8)
    }

    private func tightenOverridePanel(_ o: TightenOverride) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Kept pause").font(.headline)
                Spacer()
                Button(role: .destructive) { model.removeTightenOverride(o.id) } label: { Image(systemName: "trash") }
                    .help("Allow Tighten to cut this pause again")
                    .disabled(model.isBusy)
            }
            HStack {
                Text("\(MultitrackEditorModel.clock(model.displayTime(model.seconds(o.startFrame)), tenths: true)) – \(MultitrackEditorModel.clock(model.displayTime(model.seconds(o.endFrame)), tenths: true))")
                    .monospacedDigit()
                Text(String(format: "%.2f s", model.seconds(o.endFrame - o.startFrame))).foregroundStyle(.secondary)
            }
            Button("Allow Tighten Again") { model.removeTightenOverride(o.id) }
                .disabled(model.isBusy)
            Text("The pause stays in the edit. The next Tighten can cut it again if it still qualifies. Delete does the same.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .controlSize(.small)
        .padding(8)
    }

    private func gapPanel(_ g: Gap) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Inserted room").font(.headline)
                Spacer()
                Button(role: .destructive) { model.deleteGap(g.id) } label: { Image(systemName: "trash") }
            }
            HStack {
                Text(String(format: "%.2f s", model.seconds(g.lengthFrames))).monospacedDigit()
                Button("−0.1 s") { model.setGapLength(g.id, seconds: model.seconds(g.lengthFrames) - 0.1) }
                Button("+0.1 s") { model.setGapLength(g.id, seconds: model.seconds(g.lengthFrames) + 0.1) }
            }
            Text("Silence in both tracks. Drag audio into it.").font(.caption).foregroundStyle(.secondary)
        }
        .controlSize(.small)
        .disabled(model.isBusy)
        .padding(8)
    }

    private func selectedPanel(_ e: ReviewEdit) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Type", selection: Binding(get: { e.kind }, set: { model.setKind(e.id, $0) })) {
                ForEach(ReviewEdit.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .help("What this is. Saved as the label: e.g. a detected 'filler' that is really a cough teaches the model it isn't a filler. Changing it does not change the audio or the range. Keys: ⌥F Filler, ⌥N Noise, ⌥C Cough/sneeze, ⌥P Pop, ⌥M Other.")
            .disabled(model.isBusy)
            HStack {
                Text("\(e.kind.title) · \(scope(e))").font(.headline)
                Spacer()
                Button(e.isEnabled ? "Skip" : "Apply") { model.toggle(e.id) }
                    .disabled(model.isBusy)
                Button(role: .destructive) { model.delete(e.id) } label: { Image(systemName: "trash") }
                    .disabled(model.isBusy)
            }
            HStack {
                Text("\(MultitrackEditorModel.clock(model.displayTime(model.seconds(e.startFrame)), tenths: true)) – \(MultitrackEditorModel.clock(model.displayTime(model.seconds(e.endFrame)), tenths: true))")
                    .monospacedDigit()
                Text(String(format: "%.2f s", model.seconds(e.endFrame - e.startFrame))).foregroundStyle(.secondary)
            }
            HStack {
                if e.kind == .flaggedWord {
                    Button { model.judge(e.id, isFiller: true) } label: { Label("Mute (Y)", systemImage: "speaker.slash") }
                        .help("Mute this on its track (or use a false start or repeat that covers it), then go to the next edit")
                    Button { model.judge(e.id, isFiller: false) } label: { Label("Fine (N)", systemImage: "checkmark.circle") }
                        .help("Checked: nothing to remove here. Keep the audio and go to the next edit")
                } else if [.falseStart, .repeatPhrase, .restart, .editCue, .contentTrim].contains(e.kind) {
                    Button { model.judge(e.id, isFiller: true) } label: { Label("Remove (Y)", systemImage: "checkmark.circle") }
                        .help("Yes, a \(e.kind.title.lowercased()) to remove: apply it, save as a label, go to the next edit")
                    Button { model.judge(e.id, isFiller: false) } label: { Label("Keep (N)", systemImage: "xmark.circle") }
                        .help("Keep the audio (not a \(e.kind.title.lowercased()) to remove): skip it, save as a label, go to the next edit")
                } else if e.kind == .pop && e.isDetectedClick {
                    Button { model.judge(e.id, isFiller: true) } label: { Label("Mute Click (Y)", systemImage: "speaker.slash") }
                        .help("Yes, a digital click: keep it muted on this track (about 10 ms; no time is removed), save the decision, go to the next edit")
                    Button { model.judge(e.id, isFiller: false) } label: { Label("Keep Audio (N)", systemImage: "speaker.wave.2") }
                        .help("Not a click to remove: play this audio unmuted, save the decision, go to the next edit")
                } else if MultitrackEditorModel.isSuggestedMute(e) {
                    let cuts = model.acceptingSuggestedMuteWouldCut(e)
                    Button { model.judge(e.id, isFiller: true) } label: {
                        Label(cuts ? "Cut (Y)" : "Mute (Y)", systemImage: cuts ? "scissors" : "speaker.slash")
                    }
                    .help(cuts ? "Accept: cut this from both tracks, save the decision with its type, go to the next edit"
                          : "Accept: mute this audio, save the decision with its type, go to the next edit")
                    Button { model.judge(e.id, isFiller: false) } label: { Label("Keep Audio (N)", systemImage: "speaker.wave.2") }
                        .help("Dismiss: leave this audio in, save the decision, go to the next edit")
                } else {
                    Button { model.judge(e.id, isFiller: true) } label: { Label("Filler (Y)", systemImage: "checkmark.circle") }
                        .help("Yes, this is a filler: remove it, save as a filler label, go to the next edit")
                    Button { model.judge(e.id, isFiller: false) } label: { Label("Not a Filler (N)", systemImage: "xmark.circle") }
                        .help("Not a filler: keep the audio, save as a 'not a filler' label, go to the next edit")
                }
            }
            .disabled(model.isBusy)
            if MultitrackEditorModel.contentKinds.contains(e.kind) {
                contentControls(e)
            } else {
                HStack {
                    Button("Play Edit (P)") { model.auditionSelected(original: false) }
                        .help(model.coveredNote(e).map { "This edit is \($0): P plays the original audio around it, as O does" } ?? "")
                    Button("Play Original (O)") { model.auditionSelected(original: true) }
                }
            }
            HStack {
                nudge("Start", e) { model.setBounds(e.id, start: model.seconds(e.startFrame) + $0, commit: true) }
                nudge("End", e) { model.setBounds(e.id, end: model.seconds(e.endFrame) + $0, commit: true) }
            }
            .disabled(model.isBusy)
            if !e.note.isEmpty { Text(e.note).font(.caption).foregroundStyle(.secondary) }
            flagDetails(e)
        }
        .controlSize(.small)
        .padding(8)
    }

    /// Long edits: previews of the export and removed audio, how the edit is applied,
    /// the uncertain start edge, join warnings and the short edits it covers.
    @ViewBuilder private func contentControls(_ e: ReviewEdit) -> some View {
        let gapNote = model.gapStaysNote(e)
        HStack {
            Button("▶ Across the Cut (P)") { model.auditionAcrossCut(e.id) }
                .help("Play 3 s before, skip the edit, then 3 s after, as the editor plays it once applied (even before you apply it). Muted time stays unless a Tighten cut already shortens it.")
            Button("▶ What's Removed (O)") { model.auditionRemoved(e.id) }
                .help("Play the audio this edit removes")
        }
        if let gapNote, gapNote.offersTimeCut {
            HStack(alignment: .top) {
                Label(gapNote.text, systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Use Time Cut") { model.setContentCut(e.id, cut: true) }
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(model.isBusy)
            }
        }
        Picker("Apply as", selection: Binding(get: { e.scope == .both }, set: { model.setContentCut(e.id, cut: $0) })) {
            Text("Mute both").tag(false)
            Text("Time cut").tag(true)
        }
        .pickerStyle(.segmented)
        .help("Mute both (default): both tracks are silenced over the edit and the time stays. Tighten (in the Clean Up menu) is what closes the gap. Time cut: removes the span from both tracks exactly.")
        .disabled(model.isBusy)
        if let gapNote, !gapNote.offersTimeCut {
            Label(gapNote.text, systemImage: "info.circle")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Button("Snap Start to Previous Sentence") { model.snapStartToPreviousSentence(e.id) }
            .disabled(model.isBusy || model.previousSentenceStart(e) == nil)
            .help("The start is the uncertain edge: move it back to where the previous sentence starts (drag the handle for finer control)")
        ForEach(e.joinWarnings, id: \.self) { w in
            Label(w.text, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
        }
        let children = model.plan?.contentChildren(of: e) ?? []
        if !children.isEmpty {
            Text("Covers \(children.count) shorter edit\(children.count == 1 ? "" : "s"): applying this removes them too.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(children) { c in
                Button("Go to the \(c.kind.title.lowercased()) at \(MultitrackEditorModel.clock(model.displayTime(model.seconds(c.startFrame)), tenths: true))") {
                    model.selectedEditID = c.id
                }
                .linkButtonStyle().font(.caption)
            }
        }
    }

    /// Which listed word a flag matched (worked out now from the local list; never saved), and
    /// the false start or repeat it sits in, or the flags a false start or repeat contains.
    @ViewBuilder private func flagDetails(_ e: ReviewEdit) -> some View {
        let links = model.plan?.flaggedLinks(e) ?? []
        if e.kind == .flaggedWord {
            if let m = model.flaggedMatch(for: e) {
                Label(m.swear ? "Swear word \"\(m.heard)\""
                      : m.exact ? "Matches \"\(m.term)\"" : "Close match for \"\(m.term)\" (heard \"\(m.heard)\")", systemImage: "flag.fill")
                    .font(.caption).foregroundStyle(EditPalette.color(.flaggedWord))
            }
            ForEach(links) { r in
                Button("Go to the \(r.kind.title.lowercased()) (\(r.isEnabled ? "applied" : "not applied"))") { model.selectedEditID = r.id }
                    .linkButtonStyle().font(.caption)
                    .help("This flagged word is inside a suggested \(r.kind.title.lowercased()). Applying that removes it.")
            }
        } else if !links.isEmpty {
            Label("Contains a flagged word", systemImage: "flag.fill")
                .font(.caption).foregroundStyle(EditPalette.color(.flaggedWord))
                .help("Applying this \(e.kind.title.lowercased()) removes the flagged word")
        }
    }

    private func nudge(_ label: String, _ e: ReviewEdit, _ apply: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 2) {
            Text(label).font(.caption)
            Button("−") { apply(-0.02) }.help("Move \(label.lowercased()) 20 ms earlier")
            Button("+") { apply(0.02) }.help("Move \(label.lowercased()) 20 ms later")
        }
    }

    private func scope(_ e: ReviewEdit) -> String {
        switch e.scope {
        case .both: "both tracks (cut)"
        case .muteBoth: "both tracks muted"
        case .track(let t): t == 0 ? "track A" : "track B"
        }
    }
}

/// Left to right, then onto the next row. The filter chips used to scroll off the right edge.
struct ChipWrap: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = containerWidth(proposal, subviews: subviews)
        let lines = rows(in: width, subviews: subviews)
        let height = lines.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(0, lines.count - 1))
        return CGSize(width: width, height: height)
    }

    /// A finite proposed width is the sidebar column, so chips wrap inside it. An infinite
    /// proposal asks for one row. A zero or unspecified proposal asks how narrow the chips
    /// can go: answering with one row there forced the whole column that wide.
    private func containerWidth(_ proposal: ProposedViewSize, subviews: Subviews) -> CGFloat {
        if let width = proposal.width, width.isFinite, width > 0 { return width }
        let widths = subviews.map { $0.sizeThatFits(.unspecified).width }
        if proposal.width == .infinity {
            return max(widths.reduce(0, +) + spacing * CGFloat(max(0, widths.count - 1)), 1)
        }
        return max(widths.max() ?? 0, 1)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in rows(in: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for item in line.items {
                item.view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: item.size.width, height: item.size.height))
                x += item.size.width + spacing
            }
            y += line.height + lineSpacing
        }
    }

    private struct Row {
        var items: [(view: LayoutSubview, size: CGSize)]
        var height: CGFloat
    }

    private func rows(in width: CGFloat, subviews: Subviews) -> [Row] {
        var lines: [Row] = []
        var items: [(view: LayoutSubview, size: CGSize)] = []
        var x: CGFloat = 0
        var height: CGFloat = 0
        let limit = max(width, 1)
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if !items.isEmpty, x + size.width > limit {
                lines.append(Row(items: items, height: height))
                items = []
                x = 0
                height = 0
            }
            items.append((view, size))
            height = max(height, size.height)
            x += size.width + spacing
        }
        if !items.isEmpty { lines.append(Row(items: items, height: height)) }
        return lines
    }
}

private struct EditRow: View {
    let edit: ReviewEdit
    let model: MultitrackEditorModel
    let warningHelp: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Kind-colored wash. Rises as the playhead enters this edit, then fades.
    @State private var flash = 0.0

    var body: some View {
        let isKindVisible = model.kindFilter.contains(edit.kind)
        HStack(spacing: 8) {
            Toggle("", isOn: Binding(get: { edit.isEnabled }, set: { _ in model.toggle(edit.id) }))
                .labelsHidden().checkboxToggleStyle().disabled(model.isBusy)
            rowContent
                .help(coveredHelp ?? "")
        }
        .opacity((model.coveredNote(edit) != nil ? 0.4 : (edit.isEnabled ? 1 : 0.6)) * (isKindVisible ? 1 : 0.5))
        .help(isKindVisible ? "" : "\(edit.kind.plural) are hidden. This edit is listed while it is selected.")
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .fill(EditPalette.color(edit.kind).opacity(flash))
                .allowsHitTesting(false)
        }
        .onChange(of: model.passingEditID, initial: true) { _, id in
            if id == edit.id { showPass() }
            else if reduceMotion { flash = 0 }
        }
    }

    private var rowContent: some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 2).fill(EditPalette.color(edit.kind)).frame(width: 4, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                HStack {
                    Text(MultitrackEditorModel.clock(model.displayTime(model.seconds(edit.startFrame)), tenths: true)).monospacedDigit()
                    Text(speaker).foregroundStyle(.secondary)
                    if let s = edit.score {
                        Text(s, format: .percent.precision(.fractionLength(0))).foregroundStyle(.secondary)
                    }
                }
                Text(model.coveredNote(edit) ?? (edit.note.isEmpty ? (edit.confident ? "confident" : edit.kind.title) : edit.note))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if edit.kind == .flaggedWord || !(model.plan?.flaggedLinks(edit).isEmpty ?? true) {
                Image(systemName: "flag.fill").foregroundStyle(EditPalette.color(.flaggedWord))
                    .help(edit.kind == .flaggedWord ? "Flagged word: check this spot" : "Contains a flagged word")
            }
            if let warningHelp {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .accessibilityLabel(warningHelp)
            }
            if let d = edit.decision {
                Image(systemName: d == .rejected ? "xmark.circle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(d == .rejected ? EditPalette.cut : EditPalette.chapterAccepted)
                    .help(decisionHelp(d))
            }
        }
    }

    /// Light the row as the playhead reaches its timestamp, then let it fade.
    /// Reduced motion keeps a steady wash until the playhead leaves.
    private func showPass() {
        if reduceMotion {
            flash = 0.28
            return
        }
        flash = 0.55
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 1.8)) { flash = 0 }
        }
    }

    private var speaker: String {
        switch edit.scope {
        case .both:
            // a detected false start/repeat cut: whose words they were
            if let f = edit.proposal?.flags, f.contains("track0") { "A (cut)" } else if let f = edit.proposal?.flags, f.contains("track1") { "B (cut)" } else { "A+B" }
        case .muteBoth:
            if let f = edit.proposal?.flags, f.contains("track0") { "A (mute both)" } else if let f = edit.proposal?.flags, f.contains("track1") { "B (mute both)" } else { "A+B (mute both)" }
        case .track(let t): t == 0 ? "A" : "B"
        }
    }

    /// Tooltip for a row whose audio an applied content edit already removes.
    private var coveredHelp: String? {
        model.coveredNote(edit).map {
            "This \(edit.kind.title.lowercased()) is \($0), which removes its audio: nothing to do here. P plays the original audio around it, as O does. Y or N still saves your verdict."
        }
    }

    private func decisionHelp(_ d: ReviewEdit.Decision) -> String {
        let what = edit.kind == .filler ? "filler" : edit.kind.title.lowercased()
        if edit.kind == .flaggedWord {
            return d == .rejected ? "You checked this: nothing to remove" : "You muted this"
        }
        if edit.kind == .falseStart || edit.kind == .repeatPhrase {
            return d == .rejected ? "You chose to keep this" : (d == .adjusted ? "You adjusted this \(what)" : "You chose to remove this \(what)")
        }
        if MultitrackEditorModel.isSuggestedMute(edit), d != .adjusted {
            return d == .rejected ? "You kept this audio" : (edit.scope == .both ? "You cut this" : "You muted this")
        }
        return d == .rejected ? "You marked this not a \(what)" : (d == .adjusted ? "You adjusted this \(what)" : "You confirmed this \(what)")
    }
}


/// One chapter mark in the list: status, time, title (the keyword hint in grey until named).
struct ChapterRow: View {
    let mark: ChapterMark
    let model: MultitrackEditorModel

    var acceptance: Binding<Bool> {
        Binding(get: { mark.status == .accepted }, set: { _ in model.toggleChapterAccepted(mark.id) })
    }

    var body: some View {
        HStack(spacing: 8) {
            // The same checkbox the edit rows use: checked is accepted, unchecked is proposed or rejected.
            Toggle("", isOn: acceptance)
                .labelsHidden().checkboxToggleStyle()
                .disabled(!mark.isDetected || model.isBusy)
                .help(mark.isDetected ? (mark.status == .accepted ? "Click to move back to proposed" : "Click to accept this chapter") : "Your own chapter")
                .accessibilityLabel(mark.status == .accepted ? "Accepted chapter" : "Proposed chapter")
            if model.chapterReviewStyle == .sidebar {
                Button { model.tapChapterRow(mark.id) } label: {
                    rowLabel
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.selectedChapterID == mark.id ? .isSelected : [])
            } else {
                rowLabel
                Spacer(minLength: 0)
            }
        }
        .background {
            if model.chapterReviewStyle == .sidebar, model.selectedChapterID == mark.id {
                RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.16))
            }
        }
        .opacity(mark.status == .rejected ? 0.6 : 1)
        .help(help)
    }

    private var rowLabel: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text(MultitrackEditorModel.clock(model.displayTime(mark), tenths: true)).monospacedDigit()
                if let s = mark.score {
                    Text(s, format: .percent.precision(.fractionLength(0))).foregroundStyle(.secondary)
                } else {
                    Text("added").foregroundStyle(.secondary)
                }
            }
            Group {
                if mark.title.isEmpty {
                    // no real title yet: the export would use the topic heading (or the keywords)
                    Text(model.fallbackTitle(for: mark).map { "Untitled · \($0)" } ?? (mark.keywords.isEmpty ? "Untitled chapter" : "Untitled · \(mark.keywords)"))
                        .italic().foregroundStyle(.tertiary)
                } else {
                    Text(mark.title)
                }
            }
            .font(.caption).lineLimit(1)
            .strikethrough(mark.status == .rejected)
            if let t = model.topic(for: mark) {
                HStack(spacing: 3) {
                    Image(systemName: mark.topicSource == "user" ? "doc.text.fill" : "doc.text")
                    Text(t.heading).lineLimit(1)
                    if mark.topicSource != "user", let c = mark.matchConfidence {
                        Text(c, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                    }
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private var help: String {
        switch mark.status {
        case .pending: model.chapterReviewStyle == .sidebar
            ? "Suggested chapter start. Tap to go to it or use the checkbox to accept."
            : "Suggested chapter start: ⌘↩ accept, ⌥⌘⌫ reject"
        case .accepted: "Chapter: written into the export"
        case .rejected: "Rejected: not exported (saved as a label)"
        }
    }
}

/// The selected chapter: decide, name, retime and hear it.
struct ChapterPanel: View {
    let mark: ChapterMark
    let model: MultitrackEditorModel
    @State private var draft = ""
    @FocusState private var titleFocused: Bool

    #if os(iOS)
    var onFieldHeight: (CGFloat) -> Void = { _ in }
    @State private var linkFocused = false
    @State private var headerHeight: CGFloat?
    @State private var fieldHeight: CGFloat = 44
    @ScaledMetric(relativeTo: .body) private var fieldTextHeight: CGFloat = 21
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Room for the compact header's touch targets, button styles and padding.
    static let compactHeaderReserve: CGFloat = 80
    #endif

    var body: some View {
        Group {
            #if os(iOS)
            touchPanel
            #else
            macPanel
            #endif
        }
        .onAppear {
            #if os(iOS)
            if let pending = model.pendingChapterTitle, pending.id == mark.id {
                draft = pending.text
                return
            }
            #endif
            draft = mark.title
        }
        .onDisappear(perform: commit)
    }

    #if os(macOS)
    private var macPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Chapter · \(MultitrackEditorModel.clock(model.displayTime(mark), tenths: true))").font(.headline).monospacedDigit()
                Text(statusText).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(role: .destructive) { model.deleteChapter(mark.id) } label: { Image(systemName: "trash") }
                    .help(mark.isDetected ? "Remove (kept as a rejected suggestion)" : "Remove this chapter")
                    .disabled(model.isBusy)
            }
            let titleText = $draft
            // the model's keywords are only a hint, shown as placeholder text
            TextField(mark.keywords.isEmpty ? "Chapter title" : mark.keywords, text: titleText)
                .textFieldStyle(.roundedBorder)
                .focused($titleFocused)
                .onSubmit(commit)
                .onChange(of: titleFocused) { if !titleFocused { commit() } }
                .help(model.chapterReviewStyle == .sidebar
                      ? "Chapter title. The grey text is the detector's keywords."
                      : "Chapter title (Return to save). The grey text is the detector's keywords, not a suggested title.")
                .disabled(model.isBusy)
            if mark.title.isEmpty {
                Label(untitledNote, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            ChapterNotesSection(mark: mark, model: model, onApply: {
                draft = $0
            })
            ChapterArtEditorSection(mark: mark, model: model, title: draft)
                .disabled(model.isBusy)
            HStack {
                if mark.status == .pending {
                    Button { commit(); model.rejectChapter(mark.id) } label: { Label("Reject", systemImage: "xmark") }
                        .help(model.chapterReviewStyle == .sidebar ? "Reject this suggestion" : "Not a chapter start (⌥⌘⌫), then the next suggestion")
                    Button { commit(); model.acceptChapter(mark.id) } label: { Label("Accept", systemImage: "checkmark") }
                        .buttonStyle(.borderedProminent)
                        .help(model.chapterReviewStyle == .sidebar ? "Make it a chapter" : "Make it a chapter (⌘↩), then the next suggestion")
                } else if mark.isDetected {
                    Text(mark.status == .accepted ? "Accepted: exported as a chapter." : "Rejected: not exported.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Undo") { model.reopenChapter(mark.id) }
                } else {
                    Text("Added by you: exported as a chapter.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(model.isBusy)
            HStack {
                Button { model.playFromChapter(mark.id) } label: { Label("From Marker", systemImage: "play.fill") }
                    .help("Play the edited result from this chapter start")
                Button(model.chapterReviewStyle == .sidebar ? "Hear" : "Hear (P)") { model.hearChapter(mark.id) }
                    .help("Play a few seconds around it")
                Button("◀︎ 0.5 s") { model.nudgeChapter(mark.id, by: -0.5) }.help(model.chapterReviewStyle == .sidebar ? "Earlier" : "Earlier (⌥⌘←)")
                    .disabled(model.isBusy)
                Button("0.5 s ▶︎") { model.nudgeChapter(mark.id, by: 0.5) }.help(model.chapterReviewStyle == .sidebar ? "Later" : "Later (⌥⌘→)")
                    .disabled(model.isBusy)
            }
            Button(model.chapterReviewStyle == .sidebar ? "Add Chapter at Playhead" : "Add Chapter at Playhead (⌘N)") { model.addChapterAtPlayhead() }
                .disabled(model.isBusy)
            Text(model.chapterReviewStyle == .sidebar
                 ? "Drag the marker to move it. Accepted chapters go into the export; Mix & Finish shows them in the chapter list."
                 : "⌥⌘] / ⌥⌘[ next / previous · drag the marker to move it. Accepted chapters go into the export; Mix & Finish shows them in the chapter list.")
                .font(.caption2).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        }
        .controlSize(.small)
        .padding(8)
    }
    #else
    private var touchPanel: some View {
        GeometryReader { geometry in
            let fieldMinimum = max(fieldHeight, fieldTextHeight + 16) + 16
            let compact = geometry.size.height < (headerHeight ?? 136) + fieldMinimum
            VStack(spacing: 0) {
                measuredTouchHeader(compact: compact)
                ScrollViewReader { proxy in
                    ScrollView {
                        touchContent(proxy)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: titleFocused) { if titleFocused { proxy.scrollTo("chapter-title", anchor: .center) } }
                    .onChange(of: linkFocused) { if linkFocused { proxy.scrollTo("chapter-link", anchor: .center) } }
                    .onChange(of: compact) { revealFocusedField(proxy) }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in
                        // The keyboard changes the viewport after focus is assigned.
                        revealFocusedField(proxy)
                    }
                    .clipped()
                    .chapterDetailFrame("scroll")
                }
            }
        }
        .onChange(of: typeSize) { headerHeight = nil }
    }

    private func revealFocusedField(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            if titleFocused { proxy.scrollTo("chapter-title", anchor: .center) }
            if linkFocused { proxy.scrollTo("chapter-link", anchor: .center) }
        }
    }

    private func measuredTouchHeader(compact: Bool) -> some View {
        VStack(spacing: 0) {
            touchHeader(compact: compact)
                .padding(8)
                .fixedSize(horizontal: false, vertical: true)
                .chapterDetailFrame("header")
            Divider()
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
            if !compact { headerHeight = $0 }
        }
    }

    private func touchContent(_ proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                touchTitleField
                    .id("chapter-title")
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        fieldHeight = $0
                        onFieldHeight($0)
                    }
                    .chapterDetailFrame("titleField")
                if mark.title.isEmpty {
                    Text(touchUntitledNote)
                        .font(.caption).foregroundStyle(.orange).lineLimit(1)
                }
            }
            .chapterDetailFrame("title")
            ChapterNotesSection(mark: mark, model: model, onApply: {
                draft = $0
                if model.pendingChapterTitle?.id == mark.id { model.pendingChapterTitle = nil }
            }, onURLFocus: { linkFocused = $0 })
            ChapterArtEditorSection(mark: mark, model: model, title: draft, onPasteHelp: {
                DispatchQueue.main.async {
                    proxy.scrollTo(ChapterArtStrip.pasteHelpID, anchor: .top)
                }
            })
                .disabled(model.isBusy)
                .chapterDetailFrame("art")
            touchTiming
                .chapterDetailFrame("timing")
            Button { commit(); model.addChapterAtPlayhead() } label: {
                Text("Add Chapter at Playhead")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(model.isBusy)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
    }

    var touchUntitledNote: String {
        let title = model.fallbackTitle(for: mark) ?? mark.displayTitle
        switch mark.status {
        case .pending: return "No title yet · If accepted: \(title)"
        case .accepted: return "No title yet · Exports as \(title)"
        case .rejected: return "No title yet · Excluded from export"
        }
    }

    @ViewBuilder private func touchHeader(compact: Bool) -> some View {
        if compact {
            HStack(spacing: 4) {
                Text(MultitrackEditorModel.clock(model.displayTime(mark), tenths: true))
                    .font(.system(size: 17, weight: .semibold)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.5)
                Spacer(minLength: 0)
                touchPlayButton
                touchDecisionButtons(compact: true)
            }
            .dynamicTypeSize(.large)
        } else {
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(MultitrackEditorModel.clock(model.displayTime(mark), tenths: true))
                            .font(.headline).monospacedDigit()
                        Text(statusText.capitalized).font(.caption).foregroundStyle(.secondary)
                    }
                    .lineLimit(1).minimumScaleFactor(0.6)
                    Spacer(minLength: 0)
                    Button { model.hearChapter(mark.id) } label: {
                        Image(systemName: "ear").font(.system(size: 20)).frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Hear around chapter")
                    touchPlayButton
                }
                HStack(spacing: 8) {
                    touchDecisionButtons(compact: false)
                }
            }
        }
    }

    private var touchPlayButton: some View {
        Button { model.playFromChapter(mark.id) } label: {
            Image(systemName: "play.fill").font(.system(size: 20)).frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("Play from chapter")
        .chapterDetailFrame("play")
    }

    private func touchDecisionLabel(_ title: String, icon: String, compact: Bool) -> some View {
        Group {
            if compact {
                Image(systemName: icon).font(.system(size: 20)).frame(width: 44, height: 44)
            } else {
                Text(title).frame(maxWidth: .infinity, minHeight: 44)
            }
        }
        .contentShape(Rectangle())
    }

    private func touchDecisionButtons(compact: Bool) -> some View {
        Group {
            if mark.status == .pending {
                Button { commit(); model.rejectChapter(mark.id) } label: {
                    touchDecisionLabel("Reject", icon: "xmark", compact: compact)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .accessibilityLabel("Reject")
                .chapterDetailFrame("reject")
                Button { commit(); model.acceptChapter(mark.id) } label: {
                    touchDecisionLabel("Accept", icon: "checkmark", compact: compact)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Accept")
                .chapterDetailFrame("accept")
            } else if mark.isDetected {
                Button { commit(); model.reopenChapter(mark.id) } label: {
                    touchDecisionLabel("Undo", icon: "arrow.uturn.backward", compact: compact)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Undo")
                .chapterDetailFrame("undo")
            } else {
                Button(role: .destructive) { model.deleteChapter(mark.id) } label: {
                    touchDecisionLabel("Delete", icon: "trash", compact: compact)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Delete")
                .chapterDetailFrame("delete")
            }
        }
        .lineLimit(1).minimumScaleFactor(0.6)
        .disabled(model.isBusy)
    }

    private var touchTitleField: some View {
        TextField(mark.keywords.isEmpty ? "Chapter title" : mark.keywords, text: Binding(get: { draft }, set: { text in
            draft = text
            model.pendingChapterTitle = (mark.id, text)
        }))
        .textFieldStyle(.plain)
        .focused($titleFocused)
        .padding(8)
        .frame(minHeight: 44)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        .onSubmit(commit)
        .onChange(of: titleFocused) { if !titleFocused { commit() } }
        .onChange(of: mark.title) {
            if model.pendingChapterTitle?.id != mark.id { draft = mark.title }
        }
        .accessibilityLabel("Chapter title")
        .disabled(model.isBusy)
    }

    private var touchTiming: some View {
        HStack(spacing: 8) {
            Button { model.nudgeChapter(mark.id, by: -0.5) } label: {
                Text("0.5 s earlier").frame(maxWidth: .infinity, minHeight: 44)
            }
            Button { model.nudgeChapter(mark.id, by: 0.5) } label: {
                Text("0.5 s later").frame(maxWidth: .infinity, minHeight: 44)
            }
        }
        .buttonStyle(.bordered)
        .multilineTextAlignment(.center)
        .disabled(model.isBusy)
    }
    #endif

    private var untitledNote: String {
        if let t = model.fallbackTitle(for: mark) { return "No title yet: exported as \"\(t)\" (the topic heading) unless you pick or type one." }
        return mark.keywords.isEmpty ? "No title yet: exported as \"Chapter\"." : "No title yet: exported as the keywords \"\(mark.displayTitle)\"."
    }

    private var statusText: String {
        switch mark.status {
        case .pending: "suggested"
        case .accepted: mark.isDetected ? "accepted" : "added"
        case .rejected: "rejected"
        }
    }

    private func commit() {
        #if os(iOS)
        guard !model.isClosed, !model.isBusy, model.pendingChapterTitle?.id == mark.id else { return }
        model.pendingChapterTitle = nil
        #endif
        if draft.trimmingCharacters(in: .whitespacesAndNewlines) != mark.title { model.renameChapter(mark.id, to: draft) }
    }
}


#if os(iOS)
#if DEBUG
struct ChapterDetailFrameKey: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]

    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}
#endif

extension View {
    /// Bounds of the inspector's sections for layout checks.
    func chapterDetailFrame(_ name: String) -> some View {
        #if DEBUG
        transformAnchorPreference(key: ChapterDetailFrameKey.self, value: .bounds) { $0[name] = $1 }
        #else
        self
        #endif
    }
}
#endif


/// The editor's Export split button: clicking runs `primary`; the arrow lists every action.
enum EditorExportAction: CaseIterable {
    case mixAndOpen, exportTracks

    static let primary = EditorExportAction.mixAndOpen

    var title: String {
        switch self {
        case .mixAndOpen: return "Mix & Finish"
        case .exportTracks: return "Export Edited Tracks…"
        }
    }
}
