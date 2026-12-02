//
//  WaveformOverviewStyle.swift
//  CastSnip
//
//  The whole-episode overview look shared by the metadata window's waveform and the
//  multitrack editor's overview strip: chapter regions tinted from the chapter palette,
//  rounded amplitude bars, and the rounded viewport window.
//

import SwiftUI
import AutoEditKit

enum WaveformOverviewStyle {
    /// A tinted chapter span on the overview, in seconds of the drawn timeline.
    struct Region: Equatable {
        var start: TimeInterval
        var end: TimeInterval
        /// Index into `WaveformView.chapterPalette` (wraps).
        var colorIndex: Int
        var isSelected = false

        var color: Color { WaveformView.chapterColor(at: colorIndex) }
    }

    /// A chapter edge drawn as a line (suggested or rejected marks; accepted ones are regions).
    struct Boundary: Equatable {
        enum Kind: Equatable { case pending, rejected }
        var id: UUID
        var time: TimeInterval
        var kind: Kind
        /// Palette index of the region the mark falls in, so a suggestion reads as part of it.
        var colorIndex: Int
        var isSelected = false
    }

    /// Bars are this many points apart (one per two points, like the metadata window).
    static let barPitch: CGFloat = 2
    static let barOpacity = 0.45
    static func regionOpacity(selected: Bool) -> Double { selected ? 0.35 : 0.18 }

    // MARK: Region computation

    /// Regions for the metadata window's markers (built by `WaveformView.makeMarkers`, in order).
    static func regions(from markers: [WaveformView.Marker], duration: TimeInterval) -> [Region] {
        markers.enumerated().map { index, marker in
            Region(start: marker.time, end: marker.end ?? duration, colorIndex: index, isSelected: marker.isSelected)
        }
    }

    /// A chapter mark placed on the displayed timeline.
    struct PlacedMark: Equatable {
        var id: UUID
        var time: TimeInterval
        var status: ChapterMark.Status
    }

    /// Editor chapters as the metadata window will show them after export: accepted marks become
    /// palette-coloured regions, with a leading Intro region when none starts at 0:00 (the metadata
    /// window inserts one on open). Pending marks become dashed boundaries in the colour of the
    /// region they fall in; rejected marks are hidden unless selected.
    static func editorChapters(
        _ marks: [PlacedMark],
        duration: TimeInterval,
        selectedID: UUID?
    ) -> (regions: [Region], boundaries: [Boundary]) {
        guard duration > 0 else { return ([], []) }
        let sorted = marks.sorted { $0.time < $1.time }
        let starts = sorted.filter { $0.status == .accepted }.map { m in (id: m.id, time: min(max(0, m.time), duration)) }

        var regions: [Region] = []
        if let first = starts.first {
            var index = 0
            if first.time > introTolerance {
                regions.append(Region(start: 0, end: first.time, colorIndex: 0))
                index = 1
            }
            for (i, s) in starts.enumerated() {
                let end = i + 1 < starts.count ? starts[i + 1].time : duration
                regions.append(Region(start: s.time, end: max(s.time, end), colorIndex: index + i, isSelected: s.id == selectedID))
            }
        }

        let boundaries: [Boundary] = sorted.compactMap { m in
            let selected = m.id == selectedID
            let kind: Boundary.Kind
            switch m.status {
            case .accepted: return nil
            case .pending: kind = .pending
            case .rejected:
                guard selected else { return nil }
                kind = .rejected
            }
            let containing = regions.last { $0.start <= m.time }?.colorIndex ?? 0
            return Boundary(id: m.id, time: m.time, kind: kind, colorIndex: containing, isSelected: selected)
        }
        return (regions, boundaries)
    }

    /// Palette index for every mark, matching `editorChapters`: an accepted mark takes its
    /// region's colour, any other mark the colour of the region it falls in. The editor's lanes
    /// colour chapter marks with these so they agree with the overview.
    static func colorIndices(_ marks: [PlacedMark], duration: TimeInterval) -> [UUID: Int] {
        guard duration > 0 else { return [:] }
        let accepted = marks.filter { $0.status == .accepted }
            .map { (id: $0.id, time: min(max(0, $0.time), duration)) }
            .sorted { $0.time < $1.time }
        let offset = (accepted.first?.time ?? 0) > introTolerance ? 1 : 0
        var starts: [(time: TimeInterval, index: Int)] = []
        var result: [UUID: Int] = [:]
        for (i, m) in accepted.enumerated() {
            result[m.id] = offset + i
            starts.append((m.time, offset + i))
        }
        for m in marks where m.status != .accepted {
            result[m.id] = starts.last { $0.time <= m.time }?.index ?? 0
        }
        return result
    }

    /// A first accepted chapter this close to 0:00 counts as starting there (seconds).
    static let introTolerance: TimeInterval = 0.0005

    /// Bar heights (0...1) from interleaved min/max envelopes, one array per track, scaled so the
    /// loudest bar across all tracks is full height (the metadata window normalises its overview too).
    static func barSamples(fromMinMax tracks: [[Float]]) -> [[Float]] {
        let amplitudes = tracks.map { env in
            stride(from: 0, to: env.count - 1, by: 2).map { max(abs(env[$0]), abs(env[$0 + 1])) }
        }
        let peak = amplitudes.flatMap { $0 }.max() ?? 0
        guard peak > 0 else { return amplitudes }
        return amplitudes.map { $0.map { min(1, $0 / peak) } }
    }

    // MARK: Drawing

    static func x(_ time: TimeInterval, duration: TimeInterval, width: CGFloat) -> CGFloat {
        duration > 0 ? CGFloat(time / duration) * width : 0
    }

    static func drawRegions(_ regions: [Region], duration: TimeInterval, in ctx: GraphicsContext, size: CGSize) {
        for region in regions {
            let x0 = x(region.start, duration: duration, width: size.width)
            let x1 = x(region.end, duration: duration, width: size.width)
            let rect = CGRect(x: x0, y: 0, width: max(x1 - x0, 1), height: size.height)
            ctx.fill(Path(rect), with: .color(region.color.opacity(regionOpacity(selected: region.isSelected))))
        }
    }

    /// Rounded amplitude bars, `barPitch` apart, centred in `rect`.
    static func drawBars(_ bars: [Float], in rect: CGRect, ctx: GraphicsContext) {
        guard !bars.isEmpty else { return }
        let barWidth = rect.width / CGFloat(bars.count)
        for (index, sample) in bars.enumerated() {
            let bar = WaveformStripBaker.amplitudeBarRect(
                sample: sample,
                x: rect.minX + CGFloat(index) * barWidth,
                barWidth: barWidth,
                height: rect.height
            ).offsetBy(dx: 0, dy: rect.minY)
            let radius = WaveformStripBaker.amplitudeBarCornerRadius(for: bar)
            ctx.fill(Path(roundedRect: bar, cornerRadius: radius), with: .color(.primary.opacity(barOpacity)))
        }
    }

    static func drawBoundaries(_ boundaries: [Boundary], duration: TimeInterval, in ctx: GraphicsContext, size: CGSize) {
        for b in boundaries {
            let bx = x(b.time, duration: duration, width: size.width)
            var line = Path()
            line.move(to: CGPoint(x: bx, y: 0))
            line.addLine(to: CGPoint(x: bx, y: size.height))
            switch b.kind {
            case .pending:
                let color = WaveformView.chapterColor(at: b.colorIndex)
                ctx.stroke(line, with: .color(color.opacity(b.isSelected ? 1 : 0.85)),
                           style: StrokeStyle(lineWidth: b.isSelected ? 2.5 : 1.5, dash: [3, 2]))
            case .rejected:
                ctx.stroke(line, with: .color(.gray.opacity(0.5)), style: StrokeStyle(lineWidth: 1, dash: [1, 2]))
            }
        }
    }

    /// The visible window: a rounded CastSnip-blue frame.
    static func drawViewport(start: TimeInterval, end: TimeInterval, duration: TimeInterval, in ctx: GraphicsContext, size: CGSize) {
        guard duration > 0 else { return }
        let x0 = x(start, duration: duration, width: size.width)
        let x1 = x(end, duration: duration, width: size.width)
        let rect = CGRect(x: x0, y: 1, width: max(x1 - x0, 3), height: size.height - 2)
        let path = Path(roundedRect: rect, cornerRadius: 3)
        ctx.fill(path, with: .color(WaveformView.playedWaveform.opacity(0.15)))
        ctx.stroke(path, with: .color(WaveformView.playedWaveform), lineWidth: 1.5)
    }
}
