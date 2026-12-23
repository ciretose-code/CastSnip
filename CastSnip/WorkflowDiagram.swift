//
//  WorkflowDiagram.swift
//  CastSnip
//
//  Shared pieces of the start screen's Edit → Finish diagram: the curves that merge the
//  two host lanes into one episode, the arrows, and the host lane itself. Platform-neutral
//  SwiftUI; the Mac flow canvas and the iPad funnel both compose these.
//

import SwiftUI

extension Lane {
    var title: String { self == .a ? "Host A" : "Host B" }
    var letter: String { self == .a ? "A" : "B" }
    var color: Color { self == .a ? .blue : EditPalette.trackB }
}

extension Color {
    /// The merged (edited) episode line.
    static let episodeLine = Color.purple
    /// The step that follows: Finish.
    static let finishLine = Color.green
}

/// Two lines from the left edge (at 25% and 75% of the height), straight at first, then curving to join at the right-middle.
/// `only` draws one lane's curve, so each can be stroked in its own color.
struct MergeShape: Shape {
    var only: Lane?

    init(only: Lane? = nil) { self.only = only }

    static func joinPoint(in rect: CGRect) -> CGPoint { CGPoint(x: rect.maxX, y: rect.midY) }

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let join = Self.joinPoint(in: rect)
        for lane in [Lane.a, .b] where only == nil || only == lane {
            let y = rect.minY + rect.height * (lane == .a ? 0.25 : 0.75)
            // run straight for the first 40% of the width, then curve into the join
            let runEnd = rect.minX + rect.width * 0.4
            let bend = (runEnd + join.x) / 2
            p.move(to: CGPoint(x: rect.minX, y: y))
            p.addLine(to: CGPoint(x: runEnd, y: y))
            p.addCurve(to: join,
                       control1: CGPoint(x: bend, y: y),
                       control2: CGPoint(x: bend, y: join.y))
        }
        return p
    }
}

/// Two curves from the top edge (at 20% and 80% of the width) joining at the bottom-middle.
struct VerticalMergeShape: Shape {
    var only: Lane?

    init(only: Lane? = nil) { self.only = only }

    static func joinPoint(in rect: CGRect) -> CGPoint { CGPoint(x: rect.midX, y: rect.maxY) }

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let join = Self.joinPoint(in: rect)
        for lane in [Lane.a, .b] where only == nil || only == lane {
            let x = rect.minX + rect.width * (lane == .a ? 0.2 : 0.8)
            p.move(to: CGPoint(x: x, y: rect.minY))
            p.addCurve(to: join,
                       control1: CGPoint(x: x, y: rect.midY),
                       control2: CGPoint(x: join.x, y: rect.midY))
        }
        return p
    }
}

/// The lanes merging into one line, each curve in its host's color.
struct MergeGraphic: View {
    var vertical = false
    /// Matches the shaft of the bold 44pt arrow symbol the lines merge into.
    static let lineWidth: CGFloat = 6.5

    var body: some View {
        ZStack {
            ForEach([Lane.b, .a], id: \.self) { lane in   // A last, so blue draws on top of magenta
                if vertical {
                    VerticalMergeShape(only: lane).stroke(lane.color, style: .init(lineWidth: Self.lineWidth, lineCap: .butt))
                } else {
                    MergeShape(only: lane).stroke(lane.color, style: .init(lineWidth: Self.lineWidth, lineCap: .butt))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// The green arrow the two host curves merge into, pointing at Finish: a single SF Symbol, no separate line.
struct FlowArrow: View {
    var down = false

    var body: some View {
        Image(systemName: down ? "arrow.down" : "arrow.right")
            .font(.system(size: 44, weight: .bold))
            .foregroundStyle(Color.finishLine)
            .accessibilityHidden(true)
    }
}

enum PlaceholderWaveform {
    /// Deterministic bar heights in 0...1, so the same lane always draws the same shape.
    static func bars(seed: UInt64, count: Int) -> [Double] {
        var state = seed &* 6364136223846793005 &+ 1442695040888963407
        func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 40) / Double(1 << 24)
        }
        return (0..<count).map { k in
            let envelope = max(0.1, sin(Double(k) / 9 + Double(seed)) * 0.5 + 0.5)
            return min(1, max(0.05, envelope * (0.4 + next() * 0.6)))
        }
    }
}

private struct WaveformBars: View {
    let seed: UInt64
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let count = max(12, Int(geo.size.width / 5))
            let bars = PlaceholderWaveform.bars(seed: seed, count: count)
            HStack(alignment: .center, spacing: 2) {
                ForEach(bars.indices, id: \.self) { i in
                    Capsule().fill(color).frame(height: max(2, geo.size.height * bars[i]))
                }
            }
            .frame(maxHeight: .infinity)
        }
    }
}

/// One host's track slot: a dashed drop slot while empty, the file's name once filled.
struct HostLaneView: View {
    let lane: Lane
    let file: URL?
    var isNext = false
    var compact = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 12) {
            Text(lane.letter)
                .font(.system(size: compact ? 12 : 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: compact ? 22 : 26, height: compact ? 22 : 26)
                .background(lane.color, in: Circle())
            Text(file?.lastPathComponent ?? lane.title)
                .fontWeight(.semibold)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if file != nil {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(lane.color)
            } else if !compact {
                Text("drop track").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: compact ? 36 : 62)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(.background.secondary)   // opaque, so the merge curves read as emerging from behind the lane
                RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5))
                if !compact {
                    WaveformBars(seed: lane == .a ? 3 : 5, color: lane.color)
                        .opacity(file == nil ? 0.18 : 0.3)
                        .padding(.vertical, 10)
                        .padding(.horizontal, 54)
                }
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(lane.color.opacity(file == nil ? (pulse ? 0.95 : 0.5) : 0.9),
                              style: StrokeStyle(lineWidth: 1.5, dash: file == nil ? [6, 4] : []))
        }
        .onChange(of: isNext, initial: true) { _, next in
            guard next, !reduceMotion else { pulse = false; return }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(lane.title) track, \(file?.lastPathComponent ?? "empty")")
    }
}
