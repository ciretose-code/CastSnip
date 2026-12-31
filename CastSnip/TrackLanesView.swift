//
//  TrackLanesView.swift
//  CastSnip
//
//  Two waveform lanes on the raw (source) timeline with edit overlays:
//  silence (black where fully silent; drag a selected mute's edges), tightened pauses (striped across both lanes), individual
//  edits (colored boxes; drag the selected edit's edges to resize), chapter
//  marks (dashed while suggested; drag to move), the playhead and a drag
//  selection. Scroll to pan, pinch or ⌘-scroll to zoom.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftUI
import AutoEditKit

/// Where a silence mute is fully out of the mix. `Mute.gain` is 0 on this range
/// and ramps across `fadeFrames` inside each end.
enum SilenceWaveform {
    static func fullySilentFrames(_ mute: Mute) -> Range<Int64> {
        let length = mute.endFrame - mute.startFrame
        guard length > 0 else { return 0..<0 }
        let fade = min(mute.fadeFrames, length / 2)
        guard fade > 0 else { return mute.startFrame..<mute.endFrame }
        let lower = mute.startFrame + fade
        let upper = mute.endFrame - fade
        guard upper > lower else { return 0..<0 }
        return lower..<upper
    }
}

struct TrackLanesView: View {
    @Bindable var model: MultitrackEditorModel
    /// Height of the time bar above the lanes. On iPad it is a full touch target.
    #if os(iOS)
    static let rulerHeight: CGFloat = 44
    #else
    static let rulerHeight: CGFloat = 22
    #endif
    private var rulerHeight: CGFloat { Self.rulerHeight }
    private let laneLabels = ["A", "B"]

    private let gutterWidth: CGFloat = 46
    @State private var gainPopoverTrack: Int?
    @State private var shiftPopoverTrack: Int?

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width - gutterWidth
            let laneHeight = max(60, (geo.size.height - rulerHeight) / 2)
            HStack(spacing: 0) {
                gutter(laneHeight: laneHeight)
                    .frame(width: gutterWidth)
                ZStack(alignment: .topLeading) {
                    Canvas(rendersAsynchronously: false) { ctx, size in
                        draw(ctx, size: size, laneHeight: laneHeight)
                    }
                    // Interaction layer (mouse + scroll/zoom)
                    #if os(macOS)
                    LaneInteraction(model: model, width: width, rulerHeight: rulerHeight, laneHeight: laneHeight)
                    #else
                    LaneTouchLayer(model: model, width: width, rulerHeight: rulerHeight, laneHeight: laneHeight)
                    #endif
                    // Playhead on top, redrawn cheaply while playing
                    playhead(width: width, height: geo.size.height)
                }
                .clipped()
            }
        }
    }

    /// Ferrite-style track gutter: click the mic to mute/unmute, ⌥-click to solo.
    private func gutter(laneHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: rulerHeight)
            ForEach(0..<2, id: \.self) { t in
                let muted = t == 0 ? model.muteA : model.muteB
                let solo = t == 0 ? model.soloA : model.soloB
                let audible = model.trackGains[t] > 0
                VStack(spacing: 6) {
                    Text(laneLabels[t]).font(.caption.bold()).foregroundStyle(EditPalette.trackText(t))
                    Button {
                        if PlatformModifiers.optionIsDown {
                            if t == 0 { model.soloA.toggle() } else { model.soloB.toggle() }
                        } else {
                            if t == 0 { model.muteA.toggle() } else { model.muteB.toggle() }
                        }
                        model.updateSolo()
                    } label: {
                        Image(systemName: audible ? "mic.fill" : "mic.slash.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(muted ? EditPalette.cut : (solo ? EditPalette.solo : Color.primary))
                            .frame(width: 30, height: 26)
                            .background(RoundedRectangle(cornerRadius: 5).fill(solo ? EditPalette.solo.opacity(0.2) : Color.clear))
                    }
                    .buttonStyle(.plain)
                    .help("Track \(laneLabels[t]): click to \(muted ? "unmute" : "mute") (\(t + 1)); ⌥-click to \(solo ? "un-solo" : "solo") (⇧\(t + 1))")
                    let g = model.gainDB(t)
                    Button { gainPopoverTrack = t } label: {
                        Text(Self.dB(g)).font(.system(size: 9)).monospacedDigit()
                            .foregroundStyle(model.offsetDB(t) == 0 ? Color.secondary : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .disabled(model.plan == nil || model.isBusy)
                    .help("Edit track \(laneLabels[t]) gain. Plays at \(Self.dB(g)), with \(Self.dB(model.offsetDB(t))) added after Level tracks (\(Self.dB(model.levelGainDB(t), decimals: 1))). With Level tracks off, only your gain applies. The leveler's −1 dB peak ceiling applies before your gain.")
                    .popover(isPresented: Binding(get: { gainPopoverTrack == t },
                                                  set: { if !$0 { gainPopoverTrack = nil } }),
                             arrowEdge: .trailing) { gainPopover(t) }
                    let shift = model.trackShiftSeconds(t)
                    Button { shiftPopoverTrack = t } label: {
                        Text(Self.shiftLabel(shift)).font(.system(size: 9)).monospacedDigit()
                            .foregroundStyle(shift == 0 ? Color.secondary : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .disabled(model.plan == nil || model.isBusy)
                    .help(shiftHelp(t, seconds: shift))
                    .popover(isPresented: Binding(get: { shiftPopoverTrack == t },
                                                  set: { if !$0 { shiftPopoverTrack = nil } }),
                             arrowEdge: .trailing) { shiftPopover(t) }
                }
                .frame(maxWidth: .infinity)
                .frame(height: laneHeight)
                .background(Color(platformColor: .platformWindowBackground))
                .overlay(alignment: .top) { Divider() }
            }
            Spacer(minLength: 0)
        }
        .overlay(alignment: .trailing) { Divider() }
    }

    /// Format a signed gain at the given precision, with no sign for zero.
    static func dB(_ v: Double, decimals: Int = 0) -> String {
        let scale = pow(10, Double(decimals))
        let shown = (v * scale).rounded() / scale
        return shown == 0 ? "0 dB" : String(format: "%+.\(decimals)f dB", shown)
    }

    /// Whole-track gain for one lane, added after Level tracks for playback and export.
    private func gainPopover(_ t: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Track \(laneLabels[t]) gain").font(.headline)
            Stepper(value: Binding(get: { model.offsetDB(t) }, set: { model.setTrackGain(t, dB: $0) }),
                    in: EditPlan.trackOffsetRangeDB, step: 1) {
                Text("Your gain: \(Self.dB(model.offsetDB(t)))").monospacedDigit()
            }
            Text("Level tracks \(Self.dB(model.levelGainDB(t), decimals: 1)) · plays at \(Self.dB(model.gainDB(t), decimals: 1))")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            Button("Reset to 0 dB") { model.setTrackGain(t, dB: 0) }
                .disabled(model.offsetDB(t) == 0)
            Text("Added after Level tracks. With Level tracks off, only your gain applies. The leveler's −1 dB peak ceiling applies before your gain. Heard in playback, Mix & Finish, and Export.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .disabled(model.plan == nil || model.isBusy)
        .padding(12)
        .frame(width: 250)
    }

    /// Compact gutter label for a track's start delay.
    static func shiftLabel(_ seconds: Double) -> String {
        abs(seconds) < 0.05 ? "0s" : String(format: "%+.1fs", seconds)
    }

    private func shiftHelp(_ t: Int, seconds: Double) -> String {
        let where_ = seconds == 0 ? "at the start of its file" : "\(Self.shiftLabel(seconds)) after the start of its file"
        return "Track \(laneLabels[t]) starts \(where_). Slide the raw track so a clap lines up. Only before any edits."
    }

    /// Slide one raw track earlier or later so the two recordings share a clap.
    private func shiftPopover(_ t: Int) -> some View {
        let seconds = model.trackShiftSeconds(t)
        let can = model.canNudgeTracks
        let atStart = seconds < 0.05
        let atCap = seconds >= EditPlan.trackShiftRangeSeconds.upperBound - 0.05
        return VStack(alignment: .leading, spacing: 8) {
            Text("Track \(laneLabels[t]) start").font(.headline)
            Text(atStart ? "Starts with the file" : "Starts \(Self.shiftLabel(seconds)) later")
                .monospacedDigit()
            HStack {
                Button("Earlier 1 s") { model.nudgeTrack(t, by: -1) }
                    .disabled(!can || seconds < 1)
                Button("Earlier 0.1 s") { model.nudgeTrack(t, by: -0.1) }
                    .disabled(!can || atStart)
                Button("Later 0.1 s") { model.nudgeTrack(t, by: 0.1) }
                    .disabled(!can || atCap)
                Button("Later 1 s") { model.nudgeTrack(t, by: 1) }
                    .disabled(!can || seconds > EditPlan.trackShiftRangeSeconds.upperBound - 1)
            }
            .controlSize(.small)
            Button("Reset to the file start") { model.setTrackShift(t, seconds: 0) }
                .disabled(!can || atStart)
            Text(can
                 ? "Later moves this whole raw track right, so its clap can meet the other host. Earlier moves it left and stops at the start of the file. To bring the other host forward, nudge that track later. Heard in playback and in the export. Available until the first edit."
                 : "This start was set on the raw tracks. Clear the edits before sliding a track again.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(width: 280)
    }

    private func x(_ t: Double, _ width: CGFloat) -> CGFloat {
        CGFloat((t - model.viewStart) / model.viewDuration) * width
    }

    /// Edge handle. One lane sits three-quarters down so the waveform stays clear.
    /// The move handle in the top right corner of a selected audible section.
    static func moveHandle(in rect: CGRect) -> CGRect {
        CGRect(x: max(rect.minX + 2, rect.maxX - 26), y: rect.minY + 5, width: 22, height: 16)
    }

    /// A selection across both tracks is centered, in the gap where there is no waveform.
    private static func edgeHandle(at x: CGFloat, in rect: CGRect, centered: Bool = false) -> CGRect {
        let y = centered ? rect.midY : rect.minY + rect.height * 0.75
        return CGRect(x: x - 3, y: y - 12, width: 6, height: 24)
    }

    fileprivate static func collapsedCutHandles(_ edit: ReviewEdit, collapsed: Bool, start: CGFloat, end: CGFloat,
                                                width: CGFloat) -> (start: CGFloat, end: CGFloat)? {
        let offset: CGFloat = 8
        let inset = offset + 3
        guard collapsed, edit.isEnabled, edit.scope == .both, start == end else { return nil }
        // Keep both handles visible when the join is within one inset of the viewport.
        let center = if start >= -inset, start <= width + inset, width >= 2 * inset {
            min(max(start, inset), width - inset)
        } else { start }
        return (center - offset, center + offset)
    }

    /// With mutes hidden, an enabled mute draws nothing (unless selected). Cuts and skipped edits
    /// are not mutes: they stay.
    static func drawsEdit(_ e: ReviewEdit, showMutes: Bool, selectedID: UUID?) -> Bool {
        if showMutes || e.id == selectedID || !e.isEnabled { return true }
        return e.scope == .both
    }

    private func playhead(width: CGFloat, height: CGFloat) -> some View {
        let px = x(model.displayPlayhead, width)
        return Rectangle()
            .fill(Color.red)
            .frame(width: 1.5, height: height)
            .offset(x: px)
            .opacity(px >= 0 && px <= width ? 1 : 0)
            .allowsHitTesting(false)
    }

    /// What every layer of `draw` shares: the viewport mapping and the merged removed time.
    private struct Frame {
        let plan: EditPlan
        let width: CGFloat
        let laneHeight: CGFloat
        let rate: Double
        let lanesTop: CGFloat
        let lanesBottom: CGFloat
        /// Both-track cuts (and tightened pauses while shown), merged: each is drawn once.
        let removed: [(start: Int64, end: Int64)]
        /// Source frame to x on the displayed (edited or original) timeline.
        let xs: (Int64) -> CGFloat
        /// Whether a source-frame span reaches into the viewport.
        let visible: (Int64, Int64) -> Bool

        /// The band across both lanes for a source-frame span, if it is in view.
        func band(_ start: Int64, _ end: Int64) -> CGRect? {
            guard visible(start, end) else { return nil }
            return CGRect(x: xs(start), y: lanesTop, width: max(1, xs(end) - xs(start)), height: lanesBottom - lanesTop)
        }
    }

    /// Removed time (both-track cuts, plus tightened pauses while shown), merged so overlapping
    /// ones are drawn once: one wash and one set of slashes, never doubled lines.
    static func removedSpans(_ plan: EditPlan, showTightened: Bool) -> [(start: Int64, end: Int64)] {
        var spans: [(start: Int64, end: Int64)] = []
        var raw: [(Int64, Int64)] = plan.edits.filter { $0.isEnabled && $0.scope == .both }.map { ($0.startFrame, $0.endFrame) }
        if showTightened { raw += plan.tightenCuts.map { ($0.startFrame, $0.endFrame) } }
        for r in raw.sorted(by: { $0.0 < $1.0 }) where r.1 > r.0 {
            if let last = spans.last, r.0 <= last.end {
                spans[spans.count - 1].end = max(last.end, r.1)
            } else {
                spans.append((r.0, r.1))
            }
        }
        return spans
    }

    /// The parts of a muted span that no cut already covers (a cut's wash replaces the mute's).
    static func outsideRemoved(_ a: Int64, _ b: Int64, removed: [(start: Int64, end: Int64)]) -> [(Int64, Int64)] {
        var pieces: [(Int64, Int64)] = [(a, b)]
        for r in removed {
            pieces = pieces.flatMap { p -> [(Int64, Int64)] in
                guard r.end > p.0, r.start < p.1 else { return [p] }
                var kept: [(Int64, Int64)] = []
                if r.start > p.0 { kept.append((p.0, r.start)) }
                if r.end < p.1 { kept.append((r.end, p.1)) }
                return kept
            }
        }
        return pieces
    }

    /// Merge overlapping ranges so each column is tested against one span.
    static func mergedRanges(_ ranges: [(CGFloat, CGFloat)]) -> [(CGFloat, CGFloat)] {
        var out: [(CGFloat, CGFloat)] = []
        for span in ranges.sorted(by: { $0.0 < $1.0 }) {
            if let last = out.last, span.0 <= last.1 {
                out[out.count - 1].1 = max(last.1, span.1)
            } else {
                out.append(span)
            }
        }
        return out
    }

    /// Layers, back to front: ruler, lanes (waveform + mute wash), chapter regions, removed time,
    /// joins and inserted room, moved clips, edits, chapter marks, section mark, drag selection.
    private func draw(_ ctx: GraphicsContext, size: CGSize, laneHeight: CGFloat) {
        guard let plan = model.plan else { return }
        let width = size.width
        let rate = plan.sampleRate
        let srcLo = model.sourceTime(model.viewStart), srcHi = model.sourceTime(model.viewStart + model.viewDuration)
        let f = Frame(plan: plan, width: width, laneHeight: laneHeight, rate: rate,
                      lanesTop: rulerHeight, lanesBottom: rulerHeight + 2 * laneHeight,
                      removed: Self.removedSpans(plan, showTightened: model.showTightened),
                      xs: { x(model.displayTime(Double($0) / rate), width) },
                      visible: { Double($1) / rate > srcLo && Double($0) / rate < srcHi })

        drawRuler(ctx, width: width)
        for t in 0..<2 {
            drawLane(ctx, t, f)
            drawSelectedSilence(ctx, t, f)
            drawSelectedAudible(ctx, t, f)
        }
        let chapterColors = drawChapterRegions(ctx, f)
        drawRemovedTime(ctx, f)
        drawJoinsAndRoom(ctx, f)
        drawMoves(ctx, f)
        drawEdits(ctx, f)
        drawChapterMarks(ctx, f, colors: chapterColors)
        drawSectionMark(ctx, f)
        drawDragSelection(ctx, f)
    }

    /// One lane: background, waveform columns and the mute wash.
    /// Fully silent columns are stroked once in black. Fades at each end of a silence mute are
    /// still audible, so they keep the track color. The gray wash marks the whole mute, fades included.
    private func drawLane(_ ctx: GraphicsContext, _ t: Int, _ f: Frame) {
        let plan = f.plan, width = f.width, laneHeight = f.laneHeight
        let top = rulerHeight + CGFloat(t) * laneHeight
        let lane = CGRect(x: 0, y: top, width: width, height: laneHeight)
        ctx.fill(Path(lane), with: .color(Color(platformColor: .platformControlBackground)))
        ctx.stroke(Path(CGRect(x: 0, y: top, width: width, height: 0.5)), with: .color(.secondary.opacity(0.3)))
        let columns = max(1, Int(width))
        let p = model.peaks(track: t, columns: columns, start: model.viewStart, duration: model.viewDuration)
        let level = CGFloat(plan.trackGains[t])          // draw at the leveled size
        let mid = top + laneHeight / 2, half = (laneHeight / 2 - 4) * level
        let cap = 1 / max(level, 0.001)
        // Every span on this track where no audio plays: Remove Silence, an enabled mute of any
        // type, mute-both, and the spot a clip was moved from. All show the one mute gray.
        var muteRects: [CGRect] = []
        var spans: [(CGFloat, CGFloat)] = []      // fully silent: stroked black
        var washed: [(CGFloat, CGFloat)] = []     // the whole mute, fades included
        for m in plan.mutes where m.track == t && f.visible(m.startFrame, m.endFrame) {
            for piece in Self.outsideRemoved(m.startFrame, m.endFrame, removed: f.removed) {
                let x0 = f.xs(piece.0)
                let r = CGRect(x: x0, y: top, width: max(1, f.xs(piece.1) - x0), height: laneHeight)
                muteRects.append(r)
                washed.append((r.minX, r.maxX))
            }
            let silent = SilenceWaveform.fullySilentFrames(m)
            guard !silent.isEmpty else { continue }
            let ix0 = f.xs(silent.lowerBound), ix1 = f.xs(silent.upperBound)
            guard ix1 > ix0 else { continue }
            spans.append((ix0, ix1))
        }
        spans = Self.mergedRanges(spans)
        washed = Self.mergedRanges(washed)
        var audible = Path()
        var fading = Path()
        var muted = Path()
        var s = 0, w = 0
        for c in 0..<min(columns, p.count / 2) {
            let lo = CGFloat(p[2 * c]), hi = CGFloat(p[2 * c + 1])
            let x = CGFloat(c) + 0.5
            let y0 = mid - min(cap, hi) * half
            let y1 = mid - max(-cap, lo) * half + 0.5
            while s < spans.count && spans[s].1 <= x { s += 1 }
            while w < washed.count && washed[w].1 <= x { w += 1 }
            let silenced = s < spans.count && spans[s].0 <= x
            let inMute = w < washed.count && washed[w].0 <= x
            if silenced {
                muted.move(to: CGPoint(x: x, y: y0))
                muted.addLine(to: CGPoint(x: x, y: y1))
            } else if inMute {
                fading.move(to: CGPoint(x: x, y: y0))
                fading.addLine(to: CGPoint(x: x, y: y1))
            } else {
                audible.move(to: CGPoint(x: x, y: y0))
                audible.addLine(to: CGPoint(x: x, y: y1))
            }
        }
        ctx.stroke(audible, with: .color(EditPalette.track(t).opacity(0.85)), lineWidth: 1)
        // Inside a mute but not fully silent (a fade at each end): the track color, dimmed, so
        // it reads as on its way down and the mute clearly wins over the audio.
        if model.showMutes { ctx.stroke(fading, with: .color(EditPalette.track(t).opacity(0.3)), lineWidth: 1) }
        // One gray wash over every mute, whatever its type; overlapping mutes fill once.
        var wash = Path()
        for r in muteRects { wash.addRect(r) }
        if model.showMutes {
            ctx.fill(wash, with: .color(EditPalette.silence.opacity(EditPalette.mutedWash)))
            ctx.stroke(muted, with: .color(.black), lineWidth: 1)
        }
    }

    /// The selected silence mute on this lane: an outline and an edge handle at each end.
    private func drawSelectedSilence(_ ctx: GraphicsContext, _ t: Int, _ f: Frame) {
        let top = rulerHeight + CGFloat(t) * f.laneHeight
        guard let sel = model.selectedSilence, sel.track == t,
              let m = f.plan.silenceMutes.first(where: {
                  $0.track == t && $0.startFrame == sel.startFrame && $0.endFrame == sel.endFrame
              }), f.visible(m.startFrame, m.endFrame) else { return }
        let x0 = f.xs(m.startFrame)
        let r = CGRect(x: x0, y: top, width: max(1, f.xs(m.endFrame) - x0), height: f.laneHeight)
        ctx.stroke(Path(r), with: .color(Color.primary), lineWidth: 1.5)
        for hx in [r.minX, r.maxX] {
            let handle = Self.edgeHandle(at: hx, in: r)
            ctx.fill(Path(roundedRect: handle, cornerRadius: 2), with: .color(Color.primary))
        }
    }

    /// The selected audible section on this lane: the same surround and edge bars as a mute, plus a
    /// move handle in its top right corner.
    private func drawSelectedAudible(_ ctx: GraphicsContext, _ t: Int, _ f: Frame) {
        guard let sel = model.selectedAudible, sel.track == t, f.visible(sel.startFrame, sel.endFrame) else { return }
        let top = rulerHeight + CGFloat(t) * f.laneHeight
        let x0 = f.xs(sel.startFrame)
        let r = CGRect(x: x0, y: top, width: max(1, f.xs(sel.endFrame) - x0), height: f.laneHeight)
        ctx.stroke(Path(r), with: .color(Color.primary), lineWidth: 1.5)
        for hx in [r.minX, r.maxX] {
            ctx.fill(Path(roundedRect: Self.edgeHandle(at: hx, in: r), cornerRadius: 2), with: .color(Color.primary))
        }
        let mh = Self.moveHandle(in: r)
        ctx.fill(Path(roundedRect: mh, cornerRadius: 3), with: .color(Color.primary))
        ctx.draw(Text("⇄").font(.caption.bold()).foregroundStyle(Color(platformColor: .platformWindowBackground)),
                 at: CGPoint(x: mh.midX, y: mh.midY))
    }

    /// Chapter regions in the chapter palette at full strength (the overview shows the same
    /// regions as tints): a band along the ruler's foot, and a wash over the selected chapter.
    /// Returns the chapter color indices, which the chapter marks reuse.
    private func drawChapterRegions(_ ctx: GraphicsContext, _ f: Frame) -> [UUID: Int] {
        let placed = OverviewStrip.placedMarks(model)
        let chapterColors = WaveformOverviewStyle.colorIndices(placed, duration: model.displayDuration)
        for region in WaveformOverviewStyle.editorChapters(placed, duration: model.displayDuration,
                                                           selectedID: model.selectedChapterID).regions {
            let rx0 = max(-1, x(region.start, f.width)), rx1 = min(f.width + 1, x(region.end, f.width))
            guard rx1 > rx0 else { continue }
            ctx.fill(Path(CGRect(x: rx0, y: rulerHeight - 3, width: rx1 - rx0, height: 3)),
                     with: .color(region.color.opacity(region.isSelected ? 1 : 0.7)))
            if region.isSelected {
                ctx.fill(Path(CGRect(x: rx0, y: f.lanesTop, width: rx1 - rx0, height: f.lanesBottom - f.lanesTop)),
                         with: .color(region.color.opacity(0.08)))
            }
        }
        return chapterColors
    }

    /// Diagonal slashes in a rect, anchored to the screen grid so neighbouring bands share one set of lines.
    private func stripes(_ ctx: GraphicsContext, in r: CGRect, opacity: Double) {
        var path = Path()
        var sx = ((r.minX - r.height) / 8).rounded(.down) * 8
        while sx < r.maxX {
            path.move(to: CGPoint(x: sx, y: r.maxY))
            path.addLine(to: CGPoint(x: sx + r.height, y: r.minY))
            sx += 8
        }
        ctx.drawLayer { layer in
            layer.clip(to: Path(r))
            layer.stroke(path, with: .color(EditPalette.slash.opacity(opacity)), lineWidth: 1)
        }
    }

    /// Removed time (time cut from both tracks): one gray wash with lighter diagonal slashes over
    /// it. Every both-track cut gets it; tightened pauses too while they are shown.
    /// A pause the user restored is a dashed band over the audio that is back.
    private func drawRemovedTime(_ ctx: GraphicsContext, _ f: Frame) {
        let removed = f.removed.compactMap { f.band($0.start, $0.end) }
        var removedWash = Path()
        for r in removed { removedWash.addRect(r) }
        ctx.fill(removedWash, with: .color(EditPalette.silence.opacity(EditPalette.removedWash)))
        for r in removed { stripes(ctx, in: r, opacity: 1) }
        guard model.showTightened else { return }
        for c in f.plan.tightenCuts where model.selectedTightenCut == c {
            if let r = f.band(c.startFrame, c.endFrame) {
                ctx.stroke(Path(r), with: .color(EditPalette.silence), lineWidth: 1.5)
            }
        }
        for o in f.plan.tightenOverrides {
            guard let r = f.band(o.startFrame, o.endFrame) else { continue }
            let selected = model.selectedTightenOverrideID == o.id
            ctx.fill(Path(r), with: .color(EditPalette.silence.opacity(selected ? 0.12 : 0.06)))
            ctx.stroke(Path(r), with: .color(EditPalette.silence.opacity(selected ? 1 : 0.7)),
                       style: StrokeStyle(lineWidth: selected ? 1.5 : 1, dash: [4, 3]))
        }
    }

    /// Edited timeline: a thin red line at each join where a pause was removed, and a light band
    /// across both tracks for inserted room.
    private func drawJoinsAndRoom(_ ctx: GraphicsContext, _ f: Frame) {
        guard model.collapsed else { return }
        let plan = f.plan, rate = f.rate, width = f.width
        var joins = Path()
        for s in plan.segments where s.outputStart > 0 {
            let jx = x(Double(s.outputStart) / rate, width)
            guard jx >= 0, jx <= width else { continue }
            joins.move(to: CGPoint(x: jx, y: f.lanesTop)); joins.addLine(to: CGPoint(x: jx, y: f.lanesBottom))
        }
        ctx.stroke(joins, with: .color(EditPalette.cut.opacity(0.55)), lineWidth: 1)

        let gapSegs = plan.segments.filter(\.isGap)
        let gapsSorted = plan.gaps.sorted { $0.atFrame < $1.atFrame }
        for (seg, g) in zip(gapSegs, gapsSorted) {
            let r = CGRect(x: x(Double(seg.outputStart) / rate, width), y: f.lanesTop,
                           width: max(1, x(Double(seg.outputEnd) / rate, width) - x(Double(seg.outputStart) / rate, width)),
                           height: f.lanesBottom - f.lanesTop)
            guard r.maxX >= 0, r.minX <= width else { continue }
            let selected = g.id == model.selectedGapID
            ctx.fill(Path(r), with: .color(EditPalette.room.opacity(selected ? 0.3 : 0.2)))
            ctx.stroke(Path(r), with: .color(EditPalette.room.opacity(selected ? 0.9 : 0.4)), style: StrokeStyle(lineWidth: selected ? 2 : 1, dash: [3, 3]))
        }
    }

    /// Moved clips: where they were (dashed) and where they play (solid), plus the drag ghost.
    private func drawMoves(_ ctx: GraphicsContext, _ f: Frame) {
        let plan = f.plan, width = f.width, laneHeight = f.laneHeight
        for m in plan.moves {
            let top = rulerHeight + CGFloat(m.track) * laneHeight
            let selected = m.id == model.selectedMoveID
            if model.showMutes, f.visible(m.startFrame, m.endFrame) {
                // where it moved from: the waveform is already blank there (see peaks); outline the spot
                let from = CGRect(x: f.xs(m.startFrame), y: top + 1, width: max(2, f.xs(m.endFrame) - f.xs(m.startFrame)), height: laneHeight - 2)
                ctx.stroke(Path(roundedRect: from.insetBy(dx: 0, dy: 5), cornerRadius: 3), with: .color(EditPalette.moved.opacity(0.6)),
                           style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                if from.width > 60 {
                    ctx.draw(Text("moved").font(.caption2).foregroundStyle(EditPalette.moved.opacity(0.8)), at: CGPoint(x: from.midX, y: from.midY))
                }
            }
            let dest = plan.destination(m)
            let d0 = x(model.displayTime(ofOutput: dest), width), d1 = x(model.displayTime(ofOutput: dest + m.lengthFrames), width)
            guard d1 >= 0, d0 <= width else { continue }
            let to = CGRect(x: d0, y: top + 3, width: max(3, d1 - d0), height: laneHeight - 6)
            ctx.fill(Path(roundedRect: to, cornerRadius: 3), with: .color(EditPalette.moved.opacity(selected ? 0.32 : 0.2)))
            ctx.stroke(Path(roundedRect: to, cornerRadius: 3), with: .color(EditPalette.moved), lineWidth: selected ? 2.5 : 1.2)
            ctx.draw(Text("⇄").font(.caption2).foregroundStyle(EditPalette.moved), at: CGPoint(x: to.minX + 8, y: to.minY + 8))
        }
        if let g = model.moveGhost {
            let top = rulerHeight + CGFloat(g.track) * laneHeight
            let r = CGRect(x: x(g.start, width), y: top + 3, width: max(3, x(g.end, width) - x(g.start, width)), height: laneHeight - 6)
            ctx.fill(Path(roundedRect: r, cornerRadius: 3), with: .color(EditPalette.moved.opacity(0.18)))
            ctx.stroke(Path(roundedRect: r, cornerRadius: 3), with: .color(EditPalette.moved), style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
        }
    }

    /// Individual edits: an outline in the type color, with edge handles on the selected one.
    private func drawEdits(_ ctx: GraphicsContext, _ f: Frame) {
        let laneHeight = f.laneHeight
        for e in f.plan.edits where model.showsEdit(e) && Self.drawsEdit(e, showMutes: model.showMutes, selectedID: model.selectedEditID) {
            let selected = e.id == model.selectedEditID
            #if os(iOS)
            let splitHandles = selected ? Self.collapsedCutHandles(e, collapsed: model.collapsed,
                                                                  start: f.xs(e.startFrame), end: f.xs(e.endFrame), width: f.width) : nil
            #else
            let splitHandles: (start: CGFloat, end: CGFloat)? = nil
            #endif
            guard splitHandles != nil || f.visible(e.startFrame, e.endFrame) else { continue }
            let x0 = f.xs(e.startFrame), x1 = max(x0 + 2, f.xs(e.endFrame))
            let rect: CGRect
            switch e.scope {
            case .track(let t): rect = CGRect(x: x0, y: rulerHeight + CGFloat(t) * laneHeight + 2, width: x1 - x0, height: laneHeight - 4)
            case .both, .muteBoth: rect = CGRect(x: x0, y: f.lanesTop + 2, width: x1 - x0, height: f.lanesBottom - f.lanesTop - 4)
            }
            // A selected edit stays visible at half opacity while its type is filtered out.
            let color = EditPalette.color(e.kind).opacity(model.kindFilter.contains(e.kind) ? 1 : 0.5)
            let shape = Path(roundedRect: rect, cornerRadius: 3)
            if e.isEnabled {
                // No fill: the gray (mute) or gray with slashes (cut) is already behind this, so
                // the type color only outlines it. Where no audio plays the fill is always that gray.
                ctx.stroke(shape, with: .color(color), lineWidth: selected ? 2.5 : 1.2)
            } else {
                ctx.stroke(shape, with: .color(color.opacity(0.8)), style: StrokeStyle(lineWidth: selected ? 2.5 : 1.2, dash: [4, 3]))
            }
            if selected {
                let centered = if case .track = e.scope { false } else { true }
                for hx in [splitHandles?.start ?? rect.minX, splitHandles?.end ?? rect.maxX] {
                    let handle = Self.edgeHandle(at: hx, in: rect, centered: centered)
                    ctx.fill(Path(roundedRect: handle, cornerRadius: 2), with: .color(color))
                }
            }
        }
    }

    /// The label on a chapter's flag.
    static func flagTitle(_ c: ChapterMark) -> String {
        c.title.isEmpty ? (c.keywords.isEmpty ? "Chapter" : c.keywords) : c.title
    }

    /// Width of a chapter's flag, used to draw it on iPad and to hit-test touches on it.
    /// The label is caption 2 text, cut off at 180 points.
    static func flagWidth(_ c: ChapterMark, selected: Bool) -> CGFloat {
        #if os(macOS)
        let size = PlatformFont.preferredFont(forTextStyle: .caption2, options: [:]).pointSize
        #else
        let size = PlatformFont.preferredFont(forTextStyle: .caption2).pointSize
        #endif
        let font = PlatformFont.systemFont(ofSize: size, weight: selected ? .bold : .regular)
        let label = NSAttributedString(string: flagTitle(c), attributes: [.font: font])
        return min(180, label.size().width.rounded(.up)) + 8
    }

    /// Chapter marks: a line across both lanes and a flag in the ruler.
    private func drawChapterMarks(_ ctx: GraphicsContext, _ f: Frame, colors chapterColors: [UUID: Int]) {
        let width = f.width
        for c in model.chapters {
            let cx = x(model.displayTime(c), width)
            guard cx >= -200, cx <= width + 2 else { continue }
            let selected = c.id == model.selectedChapterID
            let colorIndex = chapterColors[c.id] ?? 0
            let color = EditPalette.laneChapter(colorIndex: colorIndex, status: c.status)
            var line = Path()
            line.move(to: CGPoint(x: cx, y: 0)); line.addLine(to: CGPoint(x: cx, y: f.lanesBottom))
            let w: CGFloat = selected ? 2.5 : (c.status == .rejected ? 1 : 1.5)
            ctx.stroke(line, with: .color(color.opacity(c.status == .rejected ? 0.6 : 1)),
                       style: StrokeStyle(lineWidth: w, dash: c.status == .accepted ? [] : [5, 3]))
            let label = ctx.resolve(Text(Self.flagTitle(c)).font(.caption2.weight(selected ? .bold : .regular)).foregroundStyle(EditPalette.chapterLabel(colorIndex: colorIndex, status: c.status)))
            #if os(macOS)
            let flagWidth = min(180, label.measure(in: CGSize(width: 180, height: rulerHeight)).width) + 8
            #else
            let flagWidth = Self.flagWidth(c, selected: selected)
            #endif
            let flag = CGRect(x: cx, y: 2, width: flagWidth, height: rulerHeight - 4)
            ctx.fill(Path(roundedRect: flag, cornerRadius: 3), with: .color(color.opacity(c.status == .pending ? 0.75 : 0.95)))
            if c.status != .accepted {
                ctx.stroke(Path(roundedRect: flag, cornerRadius: 3), with: .color(.white.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
            }
            if selected { ctx.stroke(Path(roundedRect: flag, cornerRadius: 3), with: .color(.primary), lineWidth: 1.5) }
            ctx.drawLayer { layer in
                layer.clip(to: Path(flag))
                layer.draw(label, at: CGPoint(x: flag.minX + 4, y: flag.midY), anchor: .leading)
            }
        }
    }

    /// A section start marked with [ while playing, waiting for ].
    private func drawSectionMark(_ ctx: GraphicsContext, _ f: Frame) {
        guard let mark = model.sectionMarkDisplayTime else { return }
        let mx = x(mark, f.width)
        var line = Path()
        line.move(to: CGPoint(x: mx, y: f.lanesTop))
        line.addLine(to: CGPoint(x: mx, y: f.lanesBottom))
        ctx.stroke(line, with: .color(EditPalette.selection), style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
    }

    private func drawDragSelection(_ ctx: GraphicsContext, _ f: Frame) {
        guard let sel = model.rangeSelection else { return }
        let x0 = x(model.displayTime(sel.start), f.width), x1 = x(model.displayTime(sel.end), f.width)
        let r: CGRect
        if let t = sel.track {
            r = CGRect(x: min(x0, x1), y: rulerHeight + CGFloat(t) * f.laneHeight, width: abs(x1 - x0), height: f.laneHeight)
        } else {
            r = CGRect(x: min(x0, x1), y: f.lanesTop, width: abs(x1 - x0), height: f.lanesBottom - f.lanesTop)
        }
        ctx.fill(Path(r), with: .color(EditPalette.selection.opacity(0.18)))
        ctx.stroke(Path(r), with: .color(EditPalette.selection.opacity(0.7)), lineWidth: 1)
    }

    private func drawRuler(_ ctx: GraphicsContext, width: CGFloat) {
        let ticks = ViewportMath.rulerTickIntervals(viewportDuration: model.viewDuration, width: Double(width))
        ctx.fill(Path(CGRect(x: 0, y: 0, width: width, height: rulerHeight)), with: .color(Color(platformColor: .platformWindowBackground)))
        var t = (model.viewStart / ticks.major).rounded(.down) * ticks.major
        let end = model.viewStart + model.viewDuration
        var path = Path()
        while t <= end {
            let px = x(t, width)
            let isLabel = abs((t / ticks.label).rounded() * ticks.label - t) < 1e-6
            path.move(to: CGPoint(x: px, y: rulerHeight - (isLabel ? 10 : 5)))
            path.addLine(to: CGPoint(x: px, y: rulerHeight))
            if isLabel {
                ctx.draw(Text(MultitrackEditorModel.clock(t, tenths: ticks.label < 1)).font(.caption2).foregroundStyle(.secondary),
                         at: CGPoint(x: px + 3, y: rulerHeight - 15), anchor: .leading)
            }
            t += ticks.major
        }
        ctx.stroke(path, with: .color(.secondary.opacity(0.6)), lineWidth: 1)
    }
}

/// Geometry, hit-testing, taps and drags over the track lanes, shared by the Mac pointer and touch.
/// Points are in the lanes' own space: x from their left edge, y down from the top of the ruler.
@MainActor
final class LaneInteractionController {
    struct Geometry { var width, rulerHeight, laneHeight: CGFloat }
    /// How near a point must be, in points: an edge of the selected edit, silence mute or audible section (`handle`), a chapter line in
    /// the lanes (`chapterLine`), and a chapter's flag in the ruler (`flagLeading`, `flagTrailing`).
    /// A press that moves no more than `slop` is a click. With
    /// `nearestHandle`, a press within reach of both edges takes the nearer one. The start edge wins
    /// ties except on split cut handles, and takes precedence when `nearestHandle` is off.
    struct Reach {
        var handle, chapterLine, flagLeading, flagTrailing, slop: CGFloat
        var nearestHandle = false
        /// Measures `flagTrailing` from the right edge of the flag as drawn instead of from the chapter's line.
        var flagAsDrawn = false
        var isDirectTouch = false
        static let mouse = Reach(handle: 6, chapterLine: 3, flagLeading: 4, flagTrailing: 120, slop: 3)
        static let touch = Reach(handle: 22, chapterLine: 22, flagLeading: 6, flagTrailing: 6, slop: 10, nearestHandle: true, flagAsDrawn: true, isDirectTouch: true)
        static let pencil = Reach(handle: 8, chapterLine: 6, flagLeading: 6, flagTrailing: 6, slop: 4, nearestHandle: true, flagAsDrawn: true, isDirectTouch: true)
    }
    let model: MultitrackEditorModel
    var geometry: Geometry
    var reach: Reach

    /// What a press would pick up, in the order `begin` tries them.
    enum Grab: Equatable {
        case handle(id: UUID, isStart: Bool)
        case audibleMove(MultitrackEditorModel.AudibleSelection)   // the move handle of the selected audible section
        case audible(isStart: Bool)         // an edge of the selected audible section
        case silence(isStart: Bool)         // an edge of the selected silence mute
        case chapter(UUID)
        case clip(id: UUID, offset: Int64)  // output frames from the clip's start to the press
        case selection(MultitrackEditorModel.RangeSelection)
    }
    private enum Drag {
        case none
        case select(start: Double, track: Int?)
        case handle(id: UUID, isStart: Bool, originalEdge: Double?)
        case silence(isStart: Bool)
        case audible(isStart: Bool)
        case clip(id: UUID, grab: Int64)
        case moveSelection(selection: MultitrackEditorModel.RangeSelection, start: Double)
        case chapter(id: UUID, moved: Bool)
    }
    private var drag: Drag = .none
    private var downPoint: CGPoint = .zero
    /// Set while a selection started by `beginSelection` is drawn so its ends stay within the source duration.
    private var selectionStaysInAudio = false

    init(model: MultitrackEditorModel, geometry: Geometry, reach: Reach = .mouse) {
        self.model = model; self.geometry = geometry; self.reach = reach
    }

    func time(_ x: CGFloat) -> Double {
        model.viewStart + Double(x / max(1, geometry.width)) * model.viewDuration
    }
    func xFor(_ t: Double) -> CGFloat {
        CGFloat((t - model.viewStart) / model.viewDuration) * geometry.width
    }
    func lane(_ y: CGFloat) -> Int? {
        let l = Int((y - geometry.rulerHeight) / geometry.laneHeight)
        return y < geometry.rulerHeight ? nil : (0...1).contains(l) ? l : nil
    }

    /// The chapter mark under `p`: anywhere on its flag in the ruler, or within `reach.chapterLine` of its line.
    func chapterHit(_ p: CGPoint) -> ChapterMark? {
        let marks = model.chapters
        if p.y < geometry.rulerHeight {
            // flags extend right of the line; the latest one starting left of the pointer wins
            return marks.last { m in
                let mx = xFor(model.displayTime(m))
                guard p.x >= mx - reach.flagLeading else { return false }
                let flag = reach.flagAsDrawn ? TrackLanesView.flagWidth(m, selected: m.id == model.selectedChapterID) : 0
                return p.x <= mx + flag + reach.flagTrailing
            }
        }
        return marks.min { abs(xFor(model.displayTime($0)) - p.x) < abs(xFor(model.displayTime($1)) - p.x) }
            .flatMap { abs(xFor(model.displayTime($0)) - p.x) <= reach.chapterLine ? $0 : nil }
    }

    func edit(_ e: ReviewEdit, coversLaneAt y: CGFloat) -> Bool {
        switch e.scope {
        case .both, .muteBoth: return lane(y) != nil
        case .track(let t): return lane(y) == t
        }
    }

    /// A press that did not drag. A `count` of 2 or more auditions the edit under it, or plays from audible audio or an empty stretch.
    func tap(at p: CGPoint, count: Int) {
        model.rangeSelection = nil
        let t = model.sourceTime(time(p.x))
        let f = model.frame(t)
        // clicking inside an edit selects it; otherwise move the playhead
        if let l = lane(p.y),
           let hit = model.plan?.edits.last(where: { e in
               guard model.showsEdit(e), f >= e.startFrame, f < e.endFrame else { return false }
               if case .track(let tr) = e.scope { return tr == l }
               return true
           }) {
            model.select(hit.id, audition: count >= 2, keepsView: count < 2)
            if count < 2 { model.seek(to: t) }
        } else if let l = lane(p.y),
                  let hit = model.plan?.silenceMutes.last(where: { $0.track == l && f >= $0.startFrame && f < $0.endFrame }) {
            model.selectedSilence = .init(track: hit.track, startFrame: hit.startFrame, endFrame: hit.endFrame)
            model.seek(to: t)
        } else if model.collapsed, let plan = model.plan, lane(p.y) != nil,
                  let seg = plan.gapSegment(atOutput: model.outputFrame(ofDisplay: time(p.x))),
                  let g = plan.gaps.sorted(by: { $0.atFrame < $1.atFrame })
                      .enumerated().first(where: { i, _ in plan.segments.filter(\.isGap).firstIndex(of: seg) == i })?.element {
            model.selectedEditID = nil
            model.selectedGapID = g.id
        } else if model.showTightened, let plan = model.plan,
                  let cut = plan.tightenCuts.last(where: { f >= $0.startFrame && f < $0.endFrame }) {
            model.selectedTightenCut = cut
            model.seek(to: t)
        } else if model.showTightened, let plan = model.plan,
                  let kept = plan.tightenOverrides.last(where: { f >= $0.startFrame && f < $0.endFrame }) {
            model.selectedTightenOverrideID = kept.id
            model.seek(to: t)
        } else if let l = lane(p.y), let plan = model.plan, let section = plan.audibleSection(track: l, at: f) {
            // audible audio: select it, with edge bars and a move handle
            model.selectedAudible = .init(track: l, startFrame: section.lowerBound, endFrame: section.upperBound)
            model.seek(to: t)
            if count >= 2 { model.play(from: t) }
        } else {
            model.selectedEditID = nil
            model.selectedMoveID = nil
            model.selectedGapID = nil
            model.selectedSilence = nil
            model.selectedAudible = nil
            model.selectedTightenCut = nil
            model.selectedTightenOverrideID = nil
            model.seek(to: t)
            if count >= 2 { model.play(from: t) }
        }
    }

    /// The draggable target at `p`, without changing the model or drag state.
    func grab(at p: CGPoint) -> Grab? {
        guard !model.isBusy else { return nil }
        return pressTarget(at: p)
    }

    private func editHandlePositions(_ edit: ReviewEdit) -> (start: CGFloat, end: CGFloat, split: Bool) {
        let start = xFor(model.displayTime(model.seconds(edit.startFrame)))
        let end = xFor(model.displayTime(model.seconds(edit.endFrame)))
        if reach.isDirectTouch,
           let handles = TrackLanesView.collapsedCutHandles(edit, collapsed: model.collapsed,
                                                           start: start, end: end, width: geometry.width) {
            return (handles.start, handles.end, true)
        }
        return (start, end, false)
    }

    /// Includes chapters and clips that can still be selected while editing is locked.
    private func pressTarget(at p: CGPoint) -> Grab? {
        if !model.isBusy, let e = model.selectedEdit, edit(e, coversLaneAt: p.y) {
            let handles = editHandlePositions(e)
            let edges = [(true, handles.start), (false, handles.end)]
                .map { (isStart: $0.0, distance: abs($0.1 - p.x)) }
                .filter { $0.distance <= reach.handle }
            if handles.split, !edges.isEmpty {
                return .handle(id: e.id, isStart: p.x < (handles.start + handles.end) / 2)
            }
            if let h = reach.nearestHandle ? edges.min(by: { $0.distance < $1.distance }) : edges.first {
                return .handle(id: e.id, isStart: h.isStart)
            }
        }
        if !model.isBusy, let sel = model.selectedAudible, lane(p.y) == sel.track {
            let x0 = xFor(model.displayTime(model.seconds(sel.startFrame)))
            let x1 = xFor(model.displayTime(model.seconds(sel.endFrame)))
            let top = geometry.rulerHeight + CGFloat(sel.track) * geometry.laneHeight
            let r = CGRect(x: x0, y: top, width: max(1, x1 - x0), height: geometry.laneHeight)
            // The move handle drags the whole clip, like dragging a selection.
            if TrackLanesView.moveHandle(in: r).insetBy(dx: -2, dy: -2).contains(p) {
                return .audibleMove(sel)
            }
            let edges = [(true, x0), (false, x1)]
                .map { (isStart: $0.0, distance: abs($0.1 - p.x)) }
                .filter { $0.distance <= reach.handle }
            if let h = reach.nearestHandle ? edges.min(by: { $0.distance < $1.distance }) : edges.first {
                return .audible(isStart: h.isStart)
            }
        }
        if !model.isBusy, let m = model.selectedSilenceMute, lane(p.y) == m.track {
            let edges = [(true, m.startFrame), (false, m.endFrame)]
                .map { (isStart: $0.0, distance: abs(xFor(model.displayTime(model.seconds($0.1))) - p.x)) }
                .filter { $0.distance <= reach.handle }
            if let h = reach.nearestHandle ? edges.min(by: { $0.distance < $1.distance }) : edges.first {
                return .silence(isStart: h.isStart)
            }
        }
        if let c = chapterHit(p) { return .chapter(c.id) }
        let display = time(p.x)
        if let l = lane(p.y), let plan = model.plan {
            let o = model.outputFrame(ofDisplay: display)
            if let m = plan.moves.last(where: { $0.track == l && o >= plan.destination($0) && o < plan.destination($0) + $0.lengthFrames }) {
                return .clip(id: m.id, offset: o - plan.destination(m))
            }
        }
        if !model.isBusy, let sel = model.rangeSelection, let st = sel.track, lane(p.y) == st,
           display >= model.displayTime(sel.start), display <= model.displayTime(sel.end) {
            return .selection(sel)
        }
        return nil
    }

    /// A press at `p`. A selection drag covers both tracks with `bothTracks` or from the ruler.
    /// `count` is the press's click count. A chapter pressed while a pass runs is selected at once.
    func begin(at p: CGPoint, bothTracks: Bool, count: Int = 1) {
        downPoint = p
        drag = .none
        selectionStaysInAudio = false
        switch pressTarget(at: p) {
        case .handle(let id, let isStart)?:
            guard let edit = model.selectedEdit, model.beginDrag() else { return }
            let originalEdge = editHandlePositions(edit).split ? model.seconds(isStart ? edit.startFrame : edit.endFrame) : nil
            drag = .handle(id: id, isStart: isStart, originalEdge: originalEdge)
        case .audibleMove(let sel)?:
            let range = MultitrackEditorModel.RangeSelection(track: sel.track, start: model.seconds(sel.startFrame),
                                                             end: model.seconds(sel.endFrame))
            model.selectedAudible = nil
            model.rangeSelection = range
            drag = .moveSelection(selection: range, start: time(p.x))
        case .audible(let isStart)?:
            guard model.beginDrag() else { return }
            drag = .audible(isStart: isStart)
        case .silence(let isStart)?:
            guard model.beginDrag() else { return }
            drag = .silence(isStart: isStart)
        case .chapter(let id)?:
            guard model.beginDrag() else {
                model.rangeSelection = nil
                model.selectChapter(id, audition: count >= 2)
                return
            }
            drag = .chapter(id: id, moved: false)
        case .clip(let id, let offset)?:
            model.rangeSelection = nil
            model.selectedEditID = nil
            model.selectedMoveID = id
            guard model.beginDrag() else { return }
            drag = .clip(id: id, grab: offset)
        case .selection(let sel)?:
            drag = .moveSelection(selection: sel, start: time(p.x))
        case nil:
            let both = bothTracks || p.y < geometry.rulerHeight
            drag = .select(start: model.sourceTime(time(p.x)), track: both ? nil : lane(p.y))
        }
    }

    /// Starts drawing a selection at `p` regardless of what is under the press.
    func beginSelection(at p: CGPoint, bothTracks: Bool) {
        downPoint = p
        selectionStaysInAudio = true
        let both = bothTracks || p.y < geometry.rulerHeight
        drag = .select(start: selectionTime(p.x), track: both ? nil : lane(p.y))
    }

    /// The press moved to `p`. Returns whether the view should autoscroll for this event.
    @discardableResult
    func move(to p: CGPoint) -> Bool {
        switch drag {
        case .handle(let id, let isStart, let originalEdge):
            // The join moves with the cut, so a split handle follows travel from touchdown in source time.
            let st = originalEdge.map { $0 + Double((p.x - downPoint.x) / max(1, geometry.width)) * model.viewDuration }
                ?? model.sourceTime(time(p.x))
            model.setBounds(id, start: isStart ? st : nil, end: isStart ? nil : st, commit: false)
        case .silence(let isStart):
            let st = model.sourceTime(time(p.x))
            model.setSilenceBounds(start: isStart ? st : nil, end: isStart ? nil : st)
        case .audible(let isStart):
            let st = model.sourceTime(time(p.x))
            model.setAudibleBounds(start: isStart ? st : nil, end: isStart ? nil : st)
        case .clip(let id, let grab):
            model.setMoveDestination(id, toOutput: model.outputFrame(ofDisplay: time(p.x)) - grab, commit: false)
        case .moveSelection(let sel, let start):
            let delta = time(p.x) - start
            model.moveGhost = (sel.track ?? 0, model.displayTime(sel.start) + delta, model.displayTime(sel.end) + delta)
        case .chapter(let id, let moved):
            guard moved || abs(p.x - downPoint.x) > reach.slop else { return false }
            drag = .chapter(id: id, moved: true)
            model.selectedChapterID = id
            model.moveChapter(id, toOutput: model.outputFrame(ofDisplay: max(0, time(p.x))), commit: false)
        case .select(let start, let track):
            guard abs(p.x - downPoint.x) > reach.slop else { return false }
            updateSelection(start: start, startLane: track, at: p)
        case .none: break
        }
        return true
    }

    /// The press ended at `p` with a click or tap count of `count`.
    func end(at p: CGPoint, count: Int) {
        switch drag {
        case .handle(let id, _, _):
            model.endDrag(id, enableOnMove: !reach.isDirectTouch)
        case .silence:
            model.endSilenceDrag()
        case .audible:
            model.endAudibleDrag()
        case .clip:
            model.endMoveDrag()
        case .chapter(let id, let moved):
            if moved {
                model.endChapterDrag(id)
            } else {
                model.cancelDrag()
                model.rangeSelection = nil
                model.selectChapter(id, audition: count >= 2)
            }
        case .moveSelection:
            if let g = model.moveGhost, abs(p.x - downPoint.x) > reach.slop {
                model.moveSelection(toOutput: model.outputFrame(ofDisplay: g.start))
            } else {
                tap(at: p, count: count)
            }
            model.moveGhost = nil
        case .select(let start, let track):
            if abs(p.x - downPoint.x) <= reach.slop {
                tap(at: p, count: count)
            } else {
                updateSelection(start: start, startLane: track, at: p)
            }
        case .none: break
        }
        drag = .none
    }

    /// Moves the free end of a recognized selection to `p`, including within the press slop.
    func extendSelection(to p: CGPoint) {
        guard case .select(let start, let track) = drag else { return }
        updateSelection(start: start, startLane: track, at: p)
    }

    /// Finishes a recognized selection at `p`, including within the press slop.
    func endSelection(at p: CGPoint) {
        guard case .select(let start, let track) = drag else { return }
        updateSelection(start: start, startLane: track, at: p)
        drag = .none
    }

    /// Accepts off, undecided proposals contained in `start..<end` within `slack` frames, as Yes does.
    /// Adds a manual cut unless an enabled cut of both tracks that the user added, accepted (including those
    /// proposals) or adjusted cuts at least 80% of the visible source range. Undecided automatic cuts do not count.
    /// `selection` is the added cut, else the first accepted proposal, else the covering cut.
    static func deleting(_ start: Int64, _ end: Int64, slack: Int64, fade: Int64, collapsedCuts: [Cut] = [],
                         from plan: EditPlan) -> (plan: EditPlan, selection: UUID?) {
        var p = plan
        var accepted: [UUID] = []
        for i in p.edits.indices where p.edits[i].proposal != nil && !p.edits[i].isEnabled && p.edits[i].decision == nil
            && p.edits[i].startFrame >= start - slack && p.edits[i].endFrame <= end + slack {
            p.edits[i].isEnabled = true
            p.edits[i].decision = .accepted
            p.cutIfOtherTrackMuted(at: i)
            accepted.append(p.edits[i].id)
        }
        p.promotingMutesOverMutedTracks()
        let length = visibleFrames(start, end, excluding: collapsedCuts)
        let covering = p.edits.first { edit in
            let decided = edit.proposal == nil || edit.decision == .accepted || edit.decision == .adjusted
            let overlap = visibleFrames(max(edit.startFrame, start), min(edit.endFrame, end), excluding: collapsedCuts)
            return length > 0 && edit.isEnabled && edit.scope == .both && decided && overlap * 5 >= length * 4
        }
        if let covering { return (p, accepted.first ?? covering.id) }
        let cut = ReviewEdit(kind: .manual, scope: .both, startFrame: start, endFrame: end, fadeFrames: fade,
                             isEnabled: true, note: "added by you")
        p.edits.append(cut)
        p.edits.sort { $0.startFrame < $1.startFrame }
        return (p, cut.id)
    }

    /// Counts source frames outside the merged cuts already collapsed on screen.
    private static func visibleFrames(_ lo: Int64, _ hi: Int64, excluding cuts: [Cut]) -> Int64 {
        cuts.reduce(max(0, hi - lo)) { $0 - max(0, min($1.endFrame, hi) - max($1.startFrame, lo)) }
    }

    /// Deletes a source range from both tracks as one undo step, "Delete Range", and selects the cut that removes it.
    /// Returns false while editing is locked or for a range shorter than 0.02 s.
    @discardableResult
    func deleteRange(from start: Double, to end: Double) -> Bool {
        guard !model.isBusy, let plan = model.plan else { return false }
        let lo = model.frame(start), hi = model.frame(end), minimum = model.frame(0.02)
        let collapsedCuts = model.collapsed ? plan.cuts : []
        guard Self.visibleFrames(lo, hi, excluding: collapsedCuts) >= minimum else { return false }
        let fade = model.frame(min(0.01, model.seconds(hi - lo) / 4))
        let deleted = Self.deleting(lo, hi, slack: minimum, fade: fade, collapsedCuts: collapsedCuts, from: plan)
        model.editsChanged(deleted.plan, actionName: "Delete Range")
        if let audible = model.selectedAudible,
           model.plan?.audibleSection(track: audible.track, at: audible.startFrame) != audible.startFrame..<audible.endFrame {
            model.selectedAudible = nil
        }
        model.selectedEditID = deleted.selection   // as Cut selects the cut it adds
        model.rangeSelection = nil
        return true
    }

    /// The press was interrupted at `p`, with no tap. A handle, silence or audible edge, clip or moved chapter is
    /// committed where it is, as one undo step. A selection being moved is dropped. One being drawn stays as drawn.
    func cancel(at p: CGPoint) {
        switch drag {
        case .handle, .silence, .audible, .clip, .chapter(_, true): end(at: p, count: 1)
        case .chapter: model.cancelDrag()
        case .moveSelection: model.moveGhost = nil
        case .select, .none: break
        }
        drag = .none
    }

    /// A selection started on one lane spans both tracks while the pointer is on the other lane.
    private func updateSelection(start: Double, startLane: Int?, at p: CGPoint) {
        let track = MultitrackEditorModel.RangeSelection.draggingTrack(from: startLane, pointerLane: lane(p.y))
        let t = selectionTime(p.x)
        model.rangeSelection = .init(track: track, start: min(start, t), end: max(start, t))
    }

    /// Source seconds under `x`, clamped to the audio bounds for a selection from `beginSelection`.
    private func selectionTime(_ x: CGFloat) -> Double {
        let t = model.sourceTime(time(x))
        return selectionStaysInAudio ? min(max(t, 0), model.duration) : t
    }
}

#if os(macOS)
/// AppKit view for precise mouse, scroll and pinch handling over the lanes.
private struct LaneInteraction: NSViewRepresentable {
    let model: MultitrackEditorModel
    let width: CGFloat
    let rulerHeight: CGFloat
    let laneHeight: CGFloat

    func makeNSView(context: Context) -> InteractionView {
        let v = InteractionView()
        v.owner = self
        return v
    }

    func updateNSView(_ v: InteractionView, context: Context) { v.owner = self }

    final class InteractionView: NSView {
        var owner: LaneInteraction!
        private var controller: LaneInteractionController?

        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { false }

        @MainActor private var model: MultitrackEditorModel { owner.model }

        /// Keep the controller from press to release and refresh its geometry from the current bounds.
        @MainActor private var lanes: LaneInteractionController {
            let geometry = LaneInteractionController.Geometry(width: bounds.width, rulerHeight: owner.rulerHeight, laneHeight: owner.laneHeight)
            if let controller, controller.model === model {
                controller.geometry = geometry
                return controller
            }
            let controller = LaneInteractionController(model: model, geometry: geometry)
            self.controller = controller
            return controller
        }
        @MainActor private func time(_ x: CGFloat) -> Double { lanes.time(x) }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .iBeam)
        }

        override func mouseDown(with event: NSEvent) {
            MainActor.assumeIsolated {
                lanes.begin(at: convert(event.locationInWindow, from: nil),
                            bothTracks: event.modifierFlags.contains(.option), count: event.clickCount)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            MainActor.assumeIsolated {
                if lanes.move(to: convert(event.locationInWindow, from: nil)) {
                    autoscroll(with: event)
                }
            }
        }

        override func mouseUp(with event: NSEvent) {
            MainActor.assumeIsolated {
                lanes.end(at: convert(event.locationInWindow, from: nil), count: event.clickCount)
            }
        }

        override func scrollWheel(with event: NSEvent) {
            MainActor.assumeIsolated {
                if event.modifierFlags.contains(.command) {
                    let anchor = time(convert(event.locationInWindow, from: nil).x)
                    model.zoom(by: ViewportMath.scrollZoomFactor(deltaY: Double(event.scrollingDeltaY)), around: anchor)
                    return
                }
                let dx = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
                let points = event.hasPreciseScrollingDeltas ? dx : dx * 12
                model.pan(by: -Double(points / max(1, bounds.width)) * model.viewDuration)
            }
        }

        override func magnify(with event: NSEvent) {
            MainActor.assumeIsolated {
                let anchor = time(convert(event.locationInWindow, from: nil).x)
                model.zoom(by: 1 + Double(event.magnification), around: anchor)
            }
        }
    }
}

#endif

/// Whole-episode overview in the metadata window's style (`WaveformOverviewStyle`): chapter
/// regions in the chapter palette, both tracks as rounded bars, edit ticks, and the visible window.
/// Click or drag to navigate.
struct OverviewStrip: View {
    @Bindable var model: MultitrackEditorModel

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // Waveform, chapters and edits don't depend on the playhead, so playback
                // only redraws the chrome layer (as in the metadata window).
                OverviewStripBase(model: model)
                OverviewStripChrome(model: model)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let total = model.displayDuration
                let t = Double(g.location.x / max(1, geo.size.width)) * total
                model.viewStart = max(0, min(t - model.viewDuration / 2, total - model.viewDuration))
            })
        }
        .help("Whole episode — click or drag to jump")
    }

    /// The model's chapter marks on the displayed timeline, for `WaveformOverviewStyle.editorChapters`.
    @MainActor static func placedMarks(_ model: MultitrackEditorModel) -> [WaveformOverviewStyle.PlacedMark] {
        model.chapters.map { .init(id: $0.id, time: model.displayTime($0), status: $0.status) }
    }
}

private struct OverviewStripBase: View {
    @Bindable var model: MultitrackEditorModel

    var body: some View {
        Canvas { ctx, size in
            let total = model.displayDuration
            guard let plan = model.plan, total > 0 else { return }
            let chapters = WaveformOverviewStyle.editorChapters(
                OverviewStrip.placedMarks(model), duration: total, selectedID: model.selectedChapterID)
            WaveformOverviewStyle.drawRegions(chapters.regions, duration: total, in: ctx, size: size)

            // inserted room (edited timeline)
            if model.collapsed {
                for seg in plan.segments where seg.isGap {
                    let x0 = WaveformOverviewStyle.x(Double(seg.outputStart) / plan.sampleRate, duration: total, width: size.width)
                    let x1 = WaveformOverviewStyle.x(Double(seg.outputEnd) / plan.sampleRate, duration: total, width: size.width)
                    ctx.fill(Path(CGRect(x: x0, y: 0, width: max(1, x1 - x0), height: size.height)),
                             with: .color(EditPalette.room.opacity(0.3)))
                }
            }

            // both tracks as rounded bars, one lane each
            let columns = max(1, Int(size.width / WaveformOverviewStyle.barPitch))
            let bars = WaveformOverviewStyle.barSamples(
                fromMinMax: (0..<2).map { model.peaks(track: $0, columns: columns, start: 0, duration: total) })
            let lane = size.height / 2
            for (t, trackBars) in bars.enumerated() {
                WaveformOverviewStyle.drawBars(trackBars, in: CGRect(x: 0, y: lane * CGFloat(t), width: size.width, height: lane), ctx: ctx)
            }

            // moved clips: an indigo bar along the top of their lane, at the destination
            for m in plan.moves {
                let dest = plan.destination(m)
                let x0 = WaveformOverviewStyle.x(model.displayTime(ofOutput: dest), duration: total, width: size.width)
                let x1 = WaveformOverviewStyle.x(model.displayTime(ofOutput: dest + m.lengthFrames), duration: total, width: size.width)
                ctx.fill(Path(CGRect(x: x0, y: lane * CGFloat(m.track), width: max(1.5, x1 - x0), height: 2.5)),
                         with: .color(EditPalette.moved))
            }

            // Edit ticks use their kind's colour. A selected edit whose type is hidden keeps its
            // tick at half its usual opacity, as on the track lanes.
            for e in plan.edits where model.showsEdit(e) {
                let ex = WaveformOverviewStyle.x(model.displayTime(Double(e.startFrame) / plan.sampleRate), duration: total, width: size.width)
                let dim = model.kindFilter.contains(e.kind) ? 1.0 : 0.5
                ctx.fill(Path(CGRect(x: ex, y: size.height - 4, width: 1.5, height: 4)),
                         with: .color(EditPalette.color(e.kind).opacity((e.isEnabled ? 1 : 0.4) * dim)))
            }

            WaveformOverviewStyle.drawBoundaries(chapters.boundaries, duration: total, in: ctx, size: size)
        }
    }
}

private struct OverviewStripChrome: View {
    @Bindable var model: MultitrackEditorModel

    var body: some View {
        Canvas { ctx, size in
            let total = model.displayDuration
            guard model.plan != nil, total > 0 else { return }
            WaveformOverviewStyle.drawViewport(
                start: model.viewStart, end: min(total, model.viewStart + model.viewDuration),
                duration: total, in: ctx, size: size)
            let px = WaveformOverviewStyle.x(model.displayPlayhead, duration: total, width: size.width)
            ctx.fill(Path(CGRect(x: px, y: 0, width: 1, height: size.height)), with: .color(.red))
        }
        .allowsHitTesting(false)
    }
}
