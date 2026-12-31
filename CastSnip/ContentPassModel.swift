//
//  ContentPassModel.swift
//  CastSnip
//
//  The Content pass in the multitrack editor: long restarts ("we get a sentence or so in,
//  stumble, and restart"), spoken edit cues and content sections (meta talk, crosstalk),
//  from the on-device transcript (AutoEditKit `ContentPass`). Everything is listed for
//  review and starts off. Accepting mutes both tracks over the span and the time stays.
//  Tighten (the separate toolbar pass) is what closes the gap. A time cut is the per-edit
//  alternative. Each edit carries a join check. "▶ Across the cut" previews the
//  edit enabled in the current plan, with the plan's Tighten cuts unchanged.
//
//  The settings and the edit-cue list are saved in UserDefaults and
//  Application Support/AutoEdit/EditCues.json (the list starts empty).
//

import Foundation
import Observation
import AutoEditKit

@Observable
final class ContentPassStore {
    static let shared = ContentPassStore()

    let url: URL
    private let defaults: UserDefaults
    var longRestarts: Bool { didSet { defaults.set(longRestarts, forKey: "contentLongRestarts") } }
    var editCues: Bool { didSet { defaults.set(editCues, forKey: "contentEditCues") } }
    var sections: Bool { didSet { defaults.set(sections, forKey: "contentSections") } }
    var crosstalk: Bool { didSet { defaults.set(crosstalk, forKey: "contentCrosstalk") } }
    /// Spoken edit-cue phrases (saved on every change). Empty until you add some.
    var cuePhrases: [String] { didSet { save() } }
    var lastError: String?

    init(url: URL = EditCueList.defaultURL, defaults: UserDefaults = .standard) {
        self.url = url
        self.defaults = defaults
        longRestarts = defaults.object(forKey: "contentLongRestarts") as? Bool ?? true
        editCues = defaults.object(forKey: "contentEditCues") as? Bool ?? true
        sections = defaults.object(forKey: "contentSections") as? Bool ?? true
        crosstalk = defaults.object(forKey: "contentCrosstalk") as? Bool ?? false
        cuePhrases = EditCueList.load(from: url).phrases
    }

    var options: ContentPassOptions {
        var o = ContentPassOptions()
        o.longRestarts = longRestarts; o.editCues = editCues; o.sections = sections; o.crosstalk = crosstalk
        o.cuePhrases = cuePhrases.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return o
    }

    var anythingOn: Bool { longRestarts || sections || crosstalk || (editCues && !options.cuePhrases.isEmpty) }

    /// Built-in examples not yet in the list.
    var unusedExamples: [String] {
        let have = Set(cuePhrases.map { $0.lowercased().trimmingCharacters(in: .whitespaces) })
        return EditCueList.examples.filter { !have.contains($0) }
    }

    func add(_ phrase: String = "") { cuePhrases.append(phrase) }
    func remove(at i: Int) { if cuePhrases.indices.contains(i) { cuePhrases.remove(at: i) } }

    private func save() {
        do {
            try EditCueList(phrases: cuePhrases).save(to: url)
            lastError = nil
        } catch {
            lastError = "Could not save the list: \(error.localizedDescription)"
        }
    }
}

extension MultitrackEditorModel {
    static let contentKinds: [ReviewEdit.Kind] = [.restart, .editCue, .contentTrim]
    /// Context played before and after a content edit's "▶ Across the cut".
    static let acrossContext = 3.0

    /// Content pass: long restarts, edit cues, content sections (Settings choose which).
    /// Re-running replaces the suggestions and keeps your decisions on ones that come back.
    func detectContent() {
        guard !isBusy, let plan else { return }
        let options = contentPass.options
        guard contentPass.anythingOn else {
            status = .failed("Turn on Long Restarts or Content Sections (or add edit cues) in the Content menu or Settings → Auto Edit.")
            return
        }
        let label = transcriptLabel("Finding content edits…", sources: plan.sources)
        let scope = passScope
        runReportingDetections(label, actionName: passTitle("Find Content Edits"), scope: scope) { session, plan in
            let t = try await self.ensureTranscript(session: session, sources: plan.sources)
            var fresh: [ReviewEdit] = []
            let result = session.detectContent(plan, transcript: t, options: options) { fresh = $0 }
            return (result, fresh)
        } after: { model, fresh in
            model.kindFilter.formUnion(Self.contentKinds)
            let found = model.detections(in: scope, matching: fresh) { $0.isDetectedContent }
            let warn = found.filter { !$0.joinWarnings.isEmpty }.count
            model.lastAction = found.isEmpty ? "No content edits found\(Self.place(scope))"
                : "\(found.count) content edit\(found.count == 1 ? "" : "s")\(Self.place(scope)) to review" + (warn > 0 ? " (\(warn) with join warnings, marked in the list)" : "")
            model.selectFirstVisibleEditIfNeeded(kinds: Self.contentKinds, in: scope)
        }
    }

    /// Remove the detector's content edits (ones you added stay).
    func clearContent() {
        guard let p = plan?.clearingContent() else { return }
        if let id = selectedEditID, !p.edits.contains(where: { $0.id == id }) { selectedEditID = nil }
        editsChanged(p, actionName: "Clear Content Edits")
    }

    var contentCount: Int { plan?.edits.filter(\.isDetectedContent).count ?? 0 }

    /// Mute both tracks (default, with the time kept until Tighten runs), or make a time cut.
    func setContentCut(_ id: UUID, cut: Bool) {
        guard !isBusy, let p = plan?.settingContentCut(id, cut: cut) else { return }
        editsChanged(p, actionName: cut ? "Use Time Cut" : "Use Mute Both", changedEditID: id)
    }

    /// "▶ Across the cut", and Play Edit on an unapplied edit: play the current plan with this edit
    /// enabled (Tighten cuts unchanged, no Tighten pass). Content edits get 3 s of context on each
    /// side, other kinds the audition context.
    /// A newer play, timeline seek, or stop cancels a pending preview.
    func auditionAcrossCut(_ id: UUID) {
        guard let session, let p = plan, let e = p.edits.first(where: { $0.id == id }) else { return }
        markAuditioned(id)
        // Stop now, so this request replaces what is playing (and an earlier pending preview)
        // and the end of older playback can't cancel it.
        stop()
        acrossCutTask = Task.detached(priority: .userInitiated) { [p] in
            let preview = Self.acrossCutPlan(p, enabling: id)
            await self.finishAcrossCutPreview(preview, for: e, session: session)
        }
    }

    func finishAcrossCutPreview(_ preview: EditPlan, for edit: ReviewEdit, session: AutoEditSession) {
        guard !Task.isCancelled else { return }
        acrossCutTask = nil
        // An import already in progress can replace the session after the preview starts.
        guard self.session === session, let player, let plan,
              let current = plan.edits.first(where: { $0.id == edit.id }),
              Self.hasSamePreviewEdit(edit, as: current) else { return }
        stop()
        previewingPlan = true
        var preview = preview
        preview.trackOffsetDB = plan.trackOffsetDB
        player.update(preview)
        let rate = preview.sampleRate
        let start: Double, end: Double
        if Self.contentKinds.contains(edit.kind) {
            let a = Double(preview.outputFrame(ofSource: edit.startFrame)) / rate
            let b = Double(preview.outputFrame(ofSource: edit.endFrame)) / rate
            start = max(0, a - Self.acrossContext)
            end = b + Self.acrossContext
        } else {
            let range = auditionRange(for: edit)
            start = Double(preview.outputFrame(ofSource: frame(range.lowerBound))) / rate
            end = Double(preview.outputFrame(ofSource: frame(range.upperBound))) / rate
        }
        let sourceStart = preview.sourceFrame(ofOutput: frame(start))
        let sourceEnd = preview.sourceFrame(ofOutput: frame(end))
        let sourceFrames = sourceStart...max(sourceStart, sourceEnd)
        playOutput(from: start, until: end, audition: .edit(edit.id, sourceFrames: sourceFrames))
        if !isPlaying && previewingPlan { stop() }
    }

    /// The plan as applying the edit would leave it: enabled, with a mute over a span the other
    /// track already mutes made a cut. Its Tighten cuts stay exactly as they are (no Tighten pass).
    nonisolated static func acrossCutPlan(_ plan: EditPlan, enabling id: UUID) -> EditPlan {
        var p = plan
        if let i = p.edits.firstIndex(where: { $0.id == id }), !p.edits[i].isEnabled {
            p.edits[i].isEnabled = true
            p.cutIfOtherTrackMuted(at: i)
            p.promotingMutesOverMutedTracks()
        }
        p.updateSegments()
        return p
    }

    /// Warn about long silence before auditioning. Short gaps get a note after playback or apply.
    func gapStaysNote(_ e: ReviewEdit) -> (text: String, offersTimeCut: Bool)? {
        guard e.scope == .muteBoth, let plan else { return nil }
        var remainingFrames = e.endFrame - e.startFrame
        for cut in plan.cuts {
            let start = max(cut.startFrame, e.startFrame)
            let end = min(cut.endFrame, e.endFrame)
            if end > start { remainingFrames -= end - start }
        }
        let remaining = Double(remainingFrames) / plan.sampleRate
        if remaining > 5 {
            return ("\(Self.clock(remaining)) of silence stays until you run Tighten.", true)
        }

        guard e.isEnabled || e.auditioned else { return nil }
        let shortened = plan.tightenCuts.contains { $0.startFrame < e.endFrame && $0.endFrame > e.startFrame }
        return shortened ? nil : ("The gap stays until you run Tighten.", false)
    }

    /// Help text for the warning marker on an Edits list row: every join-check warning in full.
    /// Nil when the edit has none.
    static func joinWarningHelp(_ e: ReviewEdit) -> String? {
        let warnings = e.joinWarnings
        guard !warnings.isEmpty else { return nil }
        return "Needs a listen: " + warnings.map(\.text).joined(separator: "; ")
    }

    /// "▶ What's removed": the original audio of the span.
    func auditionRemoved(_ id: UUID) {
        guard let e = plan?.edits.first(where: { $0.id == id }) else { return }
        markAuditioned(id)
        let sourceFrames = e.startFrame...max(e.startFrame, e.endFrame)
        play(from: seconds(e.startFrame), until: seconds(e.endFrame), original: true,
             audition: .edit(id, sourceFrames: sourceFrames))
    }

    /// The speaker of a content edit (from its proposal), if one.
    func contentSpeaker(_ e: ReviewEdit) -> Int? {
        if case .track(let t) = e.scope { return t }
        let f = e.proposal?.flags ?? []
        return f.contains("track0") ? 0 : (f.contains("track1") ? 1 : nil)
    }

    /// Start of the sentence before the edit's start on the speaker's track (a word after a
    /// sentence end or a pause of 0.5 s or more), in source seconds. Nil without a transcript.
    func previousSentenceStart(_ e: ReviewEdit) -> Double? {
        guard let t = transcript, let s = contentSpeaker(e), s < t.tracks.count else { return nil }
        let words = t.tracks[s], start = seconds(e.startFrame)
        var k = (words.lastIndex { $0.start < start - 0.05 }) ?? -1
        while k > 0 {
            let prev = words[k - 1].text.trimmingCharacters(in: .whitespaces)
            if prev.hasSuffix(".") || prev.hasSuffix("?") || prev.hasSuffix("!") || words[k].start - words[k - 1].end >= 0.5 { break }
            k -= 1
        }
        guard k >= 0 else { return nil }
        let floor = k > 0 ? words[k - 1].end : 0
        return max(floor, words[k].start - 0.1)
    }

    /// Move the edit's start to the previous sentence start (the uncertain edge of a restart).
    func snapStartToPreviousSentence(_ id: UUID) {
        guard let e = plan?.edits.first(where: { $0.id == id }), let s = previousSentenceStart(e) else { return }
        setBounds(id, start: s, commit: true)
    }
}
