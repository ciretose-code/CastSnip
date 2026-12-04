//
//  ContentPassModel.swift
//  CastSnip
//
//  The Content pass in the multitrack editor: long restarts ("we get a sentence or so in,
//  stumble, and restart"), spoken edit cues and content sections (meta talk, crosstalk),
//  from the on-device transcript (AutoEditKit `ContentPass`). Everything is listed for
//  review and starts off. Accepting mutes both tracks over the span and Tighten closes the
//  gap (the usual hand edit); a time cut is the per-edit alternative. Each edit carries a join
//  check, and "▶ Across the cut" always plays the post-Tighten result.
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
    /// Context played before and after "▶ Across the cut".
    static let acrossContext = 3.0

    /// Content pass: long restarts, edit cues, content sections (Settings choose which).
    /// Re-running replaces the suggestions and keeps your decisions on ones that come back.
    func detectContent() {
        guard let plan else { return }
        let options = contentPass.options
        guard contentPass.anythingOn else {
            status = .failed("Turn on Long Restarts or Content Sections (or add edit cues) in the Content menu or Settings → Auto Edit.")
            return
        }
        let tightenAfter = tightenActive
        let label = transcriptLabel("Finding content edits…", sources: plan.sources)
        run(label, actionName: "Find Content Edits") { session, plan in
            let t = try await self.ensureTranscript(session: session, sources: plan.sources)
            let p = session.detectContent(plan, transcript: t, options: options)
            return tightenAfter ? session.tighten(p) : p
        } after: { model in
            model.kindFilter.formUnion(Self.contentKinds)
            let found = model.plan?.edits.filter(\.isDetectedContent) ?? []
            let warn = found.filter { !$0.joinWarnings.isEmpty }.count
            model.lastAction = found.isEmpty ? "No content edits found"
                : "\(found.count) content edit\(found.count == 1 ? "" : "s") to review" + (warn > 0 ? " (\(warn) with join warnings, listed first)" : "")
            if model.selectedEditID == nil { model.selectedEditID = model.visibleEdits.first?.id }
        }
    }

    /// Remove the detector's content edits (ones you added stay).
    func clearContent() {
        guard let p = plan?.clearingContent() else { return }
        if let id = selectedEditID, !p.edits.contains(where: { $0.id == id }) { selectedEditID = nil }
        editsChanged(p, actionName: "Clear Content Edits")
    }

    var contentCount: Int { plan?.edits.filter(\.isDetectedContent).count ?? 0 }

    /// Mute both tracks + Tighten (default), or a time cut, for one content edit.
    func setContentCut(_ id: UUID, cut: Bool) {
        guard let p = plan?.settingContentCut(id, cut: cut) else { return }
        editsChanged(p, actionName: cut ? "Use Time Cut" : "Use Mute Both + Tighten")
    }

    /// "▶ Across the cut": 3 s before the edit, skip it, 3 s after, as it will sound
    /// with the edit applied and Tighten run (whether or not the edit is on yet).
    func auditionAcrossCut(_ id: UUID) {
        guard let session, var p = plan, let i = p.edits.firstIndex(where: { $0.id == id }) else { return }
        markAuditioned(id)
        p.edits[i].isEnabled = true
        let e = p.edits[i]
        let rate = p.sampleRate, context = Self.acrossContext
        Task.detached(priority: .userInitiated) { [p] in
            let preview = session.tighten(p)
            await MainActor.run {
                guard self.plan != nil, let player = self.player else { return }
                self.stop()
                self.previewingPlan = true
                player.update(preview)
                let a = Double(preview.outputFrame(ofSource: e.startFrame)) / rate
                let b = Double(preview.outputFrame(ofSource: e.endFrame)) / rate
                self.playOutput(from: max(0, a - context), until: b + context)
                if !self.isPlaying { self.previewingPlan = false; if let plan = self.plan { player.update(plan) } }
            }
        }
    }

    /// "▶ What's removed": the original audio of the span.
    func auditionRemoved(_ id: UUID) {
        guard let e = plan?.edits.first(where: { $0.id == id }) else { return }
        markAuditioned(id)
        play(from: seconds(e.startFrame), until: seconds(e.endFrame), original: true)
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
