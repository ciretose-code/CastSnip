//
//  AutoEditOverlay.swift
//  CastSnip
//
//  The card over the multitrack editor while Auto Edit runs, and after it finishes.
//  The three passes use the Clean Up menu's symbols and the lane colours. The footer
//  stays quiet until the card is dismissed; the finished card uses the footer's words.
//
//  Find Chapters uses the same scrim and material card (`ChapterFindOverlayCard`).
//

import SwiftUI

struct AutoEditOverlayCard: View {
    let run: AutoEditRun
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color.black.opacity(0.34)
            card
                .frame(width: 600)
        }
        // Take the overlay's proposed size. Without this, the first layout sizes the
        // scrim to the card and the editor behind it stays undimmed.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            switch run.phase {
            case .failed(let message):
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            default:
                rail
                #if os(macOS)
                if case .working(let stage, let fraction) = run.phase {
                    progress(stage: stage, fraction: fraction)
                }
                #endif
                if case .finished(let report) = run.phase {
                    Text(report.totalStat)
                        .font(.headline)
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                if case .finished = run.phase, let failure = run.findFailure {
                    Text("Find was skipped: \(failure)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if case .finished = run.phase, run.fillersSkipped {
                    Text(AutoEditRun.fillerModelNote)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if showsDismiss {
                Button("Dismiss", action: dismiss)
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .help("Dismiss (Escape)")
            }
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.22), radius: 28, y: 12)
        .padding(28)
    }

    private var showsDismiss: Bool {
        if case .working = run.phase { return false }
        return true
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: headerSymbol)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(headerColor)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(headerTitle)
                    .font(.title3.weight(.semibold))
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if case .finished(let report) = run.phase {
                    Text(report.elapsedStat)
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var headerTitle: String {
        switch run.phase {
        case .working: "Auto Edit"
        case .finished: "Auto Edit finished"
        case .failed: "Auto Edit stopped"
        }
    }

    private var headerSymbol: String {
        switch run.phase {
        case .working: "wand.and.stars"
        case .finished: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private var headerColor: Color {
        switch run.phase {
        case .working: Color.accentColor
        case .finished: EditPalette.chapterAccepted
        case .failed: EditPalette.cut
        }
    }

    private var subtitle: String {
        switch run.phase {
        case .working(let stage, _): stage.workingLine
        case .finished(let report): report.durationStat
        case .failed: "Nothing was changed."
        }
    }

    private var rail: some View {
        VStack(spacing: 8) {
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(AutoEditRun.Stage.allCases.dropLast(), id: \.self) { stage in
                        link(filled: passed(stage))
                    }
                }
                .padding(.horizontal, geo.size.width / CGFloat(AutoEditRun.Stage.allCases.count * 2))
                .frame(maxHeight: .infinity, alignment: .center)
            }
            .frame(height: 58)
            .overlay {
                HStack(spacing: 0) {
                    ForEach(AutoEditRun.Stage.allCases, id: \.self) { stage in
                        icon(stage).frame(maxWidth: .infinity)
                    }
                }
            }
            HStack(alignment: .top, spacing: 0) {
                ForEach(AutoEditRun.Stage.allCases, id: \.self) { stage in
                    labels(stage).frame(maxWidth: .infinity, alignment: .top)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(railLabel)
    }

    private func link(filled: Bool) -> some View {
        Capsule()
            .fill(filled ? Color.primary.opacity(0.55) : Color.secondary.opacity(0.22))
            .frame(height: 2)
            .frame(maxWidth: .infinity)
    }

    private func icon(_ stage: AutoEditRun.Stage) -> some View {
        let state = node(stage)
        let tint = color(stage)
        let lit = state == .active || state == .done
        return ZStack {
            Circle()
                .fill(lit ? tint.opacity(state == .active ? 0.2 : 0.12) : Color.primary.opacity(0.05))
                .overlay {
                    Circle().strokeBorder(state == .active ? tint : Color.clear, lineWidth: 2)
                }
            Image(systemName: stage.symbolName)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(lit ? tint : Color.secondary)
                .symbolEffect(.pulse, options: .repeating, isActive: state == .active && !reduceMotion)
        }
        .frame(width: 56, height: 56)
        #if os(iOS)
        .overlay {
            if let ring = run.ring(around: stage) {
                progressRing(ring, tint: tint)
                    .frame(width: Self.ringDiameter, height: Self.ringDiameter)
            }
        }
        #endif
        .overlay(alignment: .bottomTrailing) {
            if state == .done {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                    .background(Circle().fill(.regularMaterial))
                    .offset(x: 4, y: 4)
            }
        }
        .opacity(state == .waiting || state == .skipped ? 0.42 : 1)
    }

    #if os(iOS)
    /// Through the middle of the 3 pt line, which leaves 2 pt clear around the 56 pt icon.
    private static let ringDiameter: CGFloat = 63

    /// An arc filled to the reported portion, or turning dashes when there is none.
    /// With Reduce Motion the dashes stand still.
    @ViewBuilder private func progressRing(_ ring: AutoEditRun.Ring, tint: Color) -> some View {
        switch ring {
        case .portion(let fraction):
            ZStack {
                Circle().stroke(tint.opacity(0.2), lineWidth: 3)
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        case .activity:
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
                // One turn every 6 seconds. 12 dashes and 12 gaps close the circle evenly.
                let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 6) / 6
                Circle()
                    .stroke(tint.opacity(0.6), style: StrokeStyle(lineWidth: 3, dash: [.pi * Self.ringDiameter / 24]))
                    .rotationEffect(.degrees(reduceMotion ? 0 : turn * 360))
            }
        }
    }
    #endif

    private func labels(_ stage: AutoEditRun.Stage) -> some View {
        VStack(spacing: 2) {
            Text(stage.title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(node(stage) == .waiting || node(stage) == .skipped ? Color.secondary : Color.primary)
            Text(caption(stage))
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: 140)
    }

    #if os(macOS)
    /// The bar under the steps. The iPad has the ring around the running step's icon instead.
    private func progress(stage: AutoEditRun.Stage, fraction: Double?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(color(stage))
                    .frame(maxWidth: .infinity, maxHeight: 20)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(color(stage))
                    .frame(maxWidth: .infinity, maxHeight: 20)
            }
        }
    }
    #endif

    private func color(_ stage: AutoEditRun.Stage) -> Color {
        switch stage {
        case .silence: EditPalette.silence
        case .fillers: EditPalette.filler.color
        case .find: EditPalette.falseStart.color
        case .tighten: EditPalette.cut
        }
    }

    private enum Node { case waiting, active, done, skipped }

    private func node(_ stage: AutoEditRun.Stage) -> Node {
        if stage == .fillers && run.fillersSkipped { return .skipped }
        if stage == .find && run.findFailure != nil { return .skipped }
        switch run.phase {
        case .working(let current, _):
            let here = index(of: stage), now = index(of: current)
            if here < now { return .done }
            if here == now { return .active }
            return .waiting
        case .finished:
            return .done
        case .failed:
            return .waiting
        }
    }

    /// The line into the next pass is filled once this pass is no longer the current one.
    private func passed(_ stage: AutoEditRun.Stage) -> Bool {
        switch run.phase {
        case .working(let current, _): index(of: stage) < index(of: current)
        case .finished: true
        case .failed: false
        }
    }

    private func index(of stage: AutoEditRun.Stage) -> Int {
        AutoEditRun.Stage.allCases.firstIndex(of: stage) ?? 0
    }

    private func caption(_ stage: AutoEditRun.Stage) -> String {
        switch node(stage) {
        case .skipped: return stage == .find ? "Skipped" : "No model"
        case .waiting: return "Next"
        case .active:
            if case .working(_, let fraction) = run.phase, let fraction {
                return "\(Int((fraction * 100).rounded()))%"
            }
            return "Now"
        case .done:
            guard case .finished(let report) = run.phase else { return "Done" }
            switch stage {
            case .silence: return report.silenceStat
            case .fillers: return report.fillerStat
            case .find: return report.findStat
            case .tighten: return report.tightenStat
            }
        }
    }

    private var railLabel: String {
        AutoEditRun.Stage.allCases.map { stage in
            "\(stage.title), \(caption(stage))"
        }.joined(separator: ". ")
    }
}

/// Find Chapters, in the same scrim and material card as Auto Edit. One progress line while
/// the transcript and chapter model run, then the result or the failure until Dismiss.
struct ChapterFindOverlayCard: View {
    let run: ChapterFindRun
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color.black.opacity(0.34)
            card
                .frame(width: 600)
        }
        // Take the overlay's proposed size. Without this, the first layout sizes the
        // scrim to the card and the editor behind it stays undimmed.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            switch run.phase {
            case .working:
                // An unframed bar takes the window width as its height on the first layout
                // and the column collapses around it until the next Find Chapters.
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(EditPalette.chapter)
                    .frame(maxWidth: .infinity, maxHeight: 20)
            case .failed(let message):
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            case .finished(let report):
                Text(report.headline)
                    .font(.headline)
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .center)
                if report.pendingCount > 0 {
                    Text(report.message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if showsDismiss {
                Button("Dismiss", action: dismiss)
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .help("Dismiss (Escape)")
            }
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.22), radius: 28, y: 12)
        .padding(28)
    }

    private var showsDismiss: Bool {
        if case .working = run.phase { return false }
        return true
    }

    private var isWorking: Bool {
        if case .working = run.phase { return true }
        return false
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: headerSymbol)
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(headerColor)
                .symbolEffect(.pulse, options: .repeating, isActive: isWorking && !reduceMotion)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(headerTitle)
                    .font(.title3.weight(.semibold))
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if case .finished(let report) = run.phase {
                    Text(report.elapsedStat)
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var headerTitle: String {
        switch run.phase {
        case .working: "Find Chapters"
        case .finished: "Find Chapters finished"
        case .failed: "Find Chapters stopped"
        }
    }

    private var headerSymbol: String {
        switch run.phase {
        case .working: "list.bullet.rectangle"
        case .finished: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private var headerColor: Color {
        switch run.phase {
        case .working: Color.accentColor
        case .finished: EditPalette.chapterAccepted
        case .failed: EditPalette.cut
        }
    }

    private var subtitle: String {
        switch run.phase {
        case .working(let label): label
        case .finished(let report): report.pendingCount == 0 ? report.message : "Suggestions stay dashed until you accept them."
        case .failed: "Nothing was changed."
        }
    }
}
