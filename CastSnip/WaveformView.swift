//
//  WaveformView.swift
//  CastSnip
//
//  Created by AI Assistant on 1/31/26.
//

import SwiftUI
import AVFoundation
import Accelerate
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct WaveformView: View {
    let audioFile: AVAudioFile?

    /// Number of overview buckets for the whole file. Zoomed-in windows load finer detail on demand.
    let sampleCount: Int

    /// Viewport start time (seconds from start of audio).
    let viewportStart: TimeInterval

    /// Viewport duration in seconds (typically ~20s).
    let viewportDuration: TimeInterval

    /// Current playback time (seconds from start of audio).
    let currentTime: TimeInterval

    /// When true, skip expensive per-frame chrome (chapter title pills) so playback stays fluid.
    var isPlaying: Bool = false

    /// When true during playback, the detail strip stays centered on the playhead.
    /// A trackpad pan sets this false until the user snaps the window again.
    var followsPlayhead: Bool = true

    /// Called when the user clicks/taps the waveform to seek.
    let onSeek: (TimeInterval) -> Void

    /// Called when the user scrolls to pan the viewport.
    let onViewportPan: (TimeInterval) -> Void

    /// Called while a chapter boundary is dragged, with the proposed start time.
    var onMarkerMove: (UUID, TimeInterval) -> Void = { _, _ in }

    /// Called once a chapter boundary drag finishes.
    var onMarkerMoveEnded: (UUID) -> Void = { _ in }

    /// Called when the user double-clicks the waveform to add a chapter there.
    var onAddChapter: (TimeInterval) -> Void = { _ in }

    #if os(iOS)
    /// Called after the seek when the user taps the waveform (not while scrubbing).
    var onTap: (TimeInterval) -> Void = { _ in }
    #endif

    /// Called when the user clicks or drags in the overview strip; the window recenters on that time (no seek).
    var onOverviewSeek: (TimeInterval) -> Void = { _ in }

    /// Continuous zoom: factor > 1 zooms in, around the time under the cursor / fingers (nil = playhead).
    var onZoom: (Double, TimeInterval?) -> Void = { _, _ in }

    private let detailHeight: CGFloat = 172
    private let overviewHeight: CGFloat = 32
    private let rulerHeight: CGFloat = 22

    @State private var peaks = WaveformPeakStore()
    @State private var canvasWidth: CGFloat = 0
    @State private var followEpoch = 0

    /// Optional markers to draw as vertical bars over the waveform.
    /// Times are seconds from start of audio.
    let markers: [Marker]

    /// Played waveform. Always CastSnip blue, even when the system accent overrides the app's.
    static let playedWaveform = Color.castSnipBlue

    /// Chapter region tints, all cool: two purples, two blues, two greens, ordered so neighbours differ. Shared with the chapter list.
    /// CastSnip blue is reserved for the accent / played wash, not chapters.
    static let chapterPalette: [Color] = [
        Color(red: 100 / 255, green: 52 / 255, blue: 155 / 255),   // purple #64349B
        Color(red: 52 / 255, green: 155 / 255, blue: 99 / 255),    // green  #349B63
        Color(red: 59 / 255, green: 95 / 255, blue: 208 / 255),    // blue   #3B5FD0
        Color(red: 160 / 255, green: 112 / 255, blue: 220 / 255),  // lilac  #A070DC
        Color(red: 107 / 255, green: 191 / 255, blue: 89 / 255),   // leaf   #6BBF59
        Color(red: 108 / 255, green: 140 / 255, blue: 240 / 255),  // sky    #6C8CF0
    ]

    static func chapterColor(at index: Int) -> Color {
        chapterPalette[index % chapterPalette.count]
    }

    struct Marker: Identifiable, Hashable {
        let id: UUID
        let time: TimeInterval
        let color: Color
        let lineWidth: CGFloat
        let label: String?
        /// End of the chapter region that starts at this marker, if known.
        var end: TimeInterval?
        var isSelected: Bool = false
        var isHidden: Bool = false
        /// Locked boundaries (the first chapter's start) can't be dragged.
        var isLocked: Bool = false

        init(
            id: UUID = UUID(),
            time: TimeInterval,
            color: Color = .red,
            lineWidth: CGFloat = 2,
            label: String? = nil,
            end: TimeInterval? = nil,
            isSelected: Bool = false,
            isHidden: Bool = false,
            isLocked: Bool = false
        ) {
            self.id = id
            self.time = time
            self.color = color
            self.lineWidth = lineWidth
            self.label = label
            self.end = end
            self.isSelected = isSelected
            self.isHidden = isHidden
            self.isLocked = isLocked
        }
    }

    static func makeMarkers(from chapters: [Chapter], selectedID: UUID? = nil) -> [Marker] {
        let sorted = chapters.sorted()
        return sorted.enumerated().map { index, chapter in
            let title = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let nextStart = index + 1 < sorted.count ? sorted[index + 1].startTime : chapter.endTime
            return Marker(
                id: chapter.id,
                time: TimeInterval(chapter.startTime) / 1000.0,
                color: chapterColor(at: index),
                lineWidth: 2,
                label: title.isEmpty ? "Chapter" : title,
                end: nextStart > chapter.startTime ? TimeInterval(nextStart) / 1000.0 : nil,
                isSelected: chapter.id == selectedID,
                isHidden: chapter.isHidden,
                isLocked: index == 0
            )
        }
    }

    init(
        audioFile: AVAudioFile?,
        sampleCount: Int = 2000,
        viewportStart: TimeInterval,
        viewportDuration: TimeInterval,
        currentTime: TimeInterval,
        isPlaying: Bool = false,
        followsPlayhead: Bool = true,
        markers: [Marker] = [],
        onSeek: @escaping (TimeInterval) -> Void = { _ in },
        onViewportPan: @escaping (TimeInterval) -> Void = { _ in }
    ) {
        self.audioFile = audioFile
        self.sampleCount = sampleCount
        self.viewportStart = viewportStart
        self.viewportDuration = viewportDuration
        self.currentTime = currentTime
        self.isPlaying = isPlaying
        self.followsPlayhead = followsPlayhead
        self.markers = markers
        self.onSeek = onSeek
        self.onViewportPan = onViewportPan
    }

    private var audioDuration: TimeInterval { peaks.duration }

    /// The detail tiles to load for the current viewport, or nil when it draws from the overview.
    private var detailRequest: DetailRequest? {
        guard let window = viewportWindow(), window.duration <= WaveformPeakStore.maxDetailWindow else { return nil }
        let tiles = WaveformSampling.tiles(
            covering: window.start,
            to: window.end,
            tileDuration: WaveformPeakStore.tileDuration,
            audioDuration: audioDuration
        )
        return DetailRequest(url: peaks.url, tiles: tiles, start: window.start, end: window.end)
    }

    private struct DetailRequest: Equatable {
        let url: URL?
        let tiles: ClosedRange<Int>
        let start: TimeInterval
        let end: TimeInterval

        // Restart loading only when the set of tiles changes, not on every scroll step.
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.url == rhs.url && lhs.tiles == rhs.tiles
        }
    }

    var body: some View {
        ZStack {
            if peaks.isLoading || peaks.url != audioFile?.url {
                ProgressView("Building Audio Waveform...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if peaks.overview.isEmpty {
                Text("No audio data")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    // The editor's treatment: lane fill, ruler fill, hairline between.
                    detail
                        .background(Color(platformColor: .platformControlBackground))
                    Canvas { context, size in
                        drawViewportTimestamps(context: context, size: size)
                    }
                    .frame(height: rulerHeight)
                    .background(Color(platformColor: .platformWindowBackground))
                    .overlay(alignment: .top) {
                        Rectangle().fill(Color.secondary.opacity(0.3)).frame(height: 0.5)
                    }
                    Divider()
                    overview
                }
            }
        }
        .task(id: audioFile?.url) {
            await peaks.loadOverview(url: audioFile?.url, bucketCount: sampleCount)
        }
        .task(id: detailRequest) {
            guard let request = detailRequest else { return }
            await peaks.loadDetail(start: request.start, end: request.end)
        }
    }

    // MARK: - Overview

    private var overview: some View {
        // Base waveform/regions are stable during playback; only the window + playhead move.
        ZStack {
            OverviewStaticCanvas(
                overview: peaks.overview,
                audioDuration: audioDuration,
                markers: markers
            )
            .equatable()

            Canvas { context, size in
                drawOverviewChrome(context: context, size: size)
            }
        }
        .frame(height: overviewHeight)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard audioDuration > 0, canvasWidth > 0 else { return }
                    let progress = min(max(value.location.x / canvasWidth, 0), 1)
                    followEpoch += 1
                    onOverviewSeek(progress * audioDuration)
                }
        )
        .help("Whole episode — click or drag to move the view")
    }

    private func drawOverviewChrome(context: GraphicsContext, size: CGSize) {
        guard audioDuration > 0 else { return }
        let width = size.width
        let height = size.height

        if let window = viewportWindow() {
            WaveformOverviewStyle.drawViewport(start: window.start, end: window.end, duration: audioDuration, in: context, size: size)
        }

        let playheadX = CGFloat(currentTime / audioDuration) * width
        // Same as the editor's overview: a 1 pt red bar.
        context.fill(Path(CGRect(x: playheadX, y: 0, width: 1, height: height)), with: .color(.red))
    }

    // MARK: - Detail

    private var detail: some View {
        WaveformDetailRepresentable(
            model: WaveformDetailModel(
                viewportStart: viewportStart,
                viewportDuration: viewportDuration,
                currentTime: currentTime,
                isPlaying: isPlaying,
                audioDuration: audioDuration,
                overview: peaks.overview,
                overviewBucketDuration: peaks.overviewBucketDuration,
                tiles: peaks.tiles,
                markers: markers,
                followEpoch: followEpoch,
                followsPlayhead: followsPlayhead,
                fileURL: peaks.url,
                peakScale: peaks.peakScale
            ),
            onSeek: onSeek,
            onViewportPan: onViewportPan,
            onMarkerMove: onMarkerMove,
            onMarkerMoveEnded: onMarkerMoveEnded,
            onAddChapter: onAddChapter,
            onZoom: onZoom
        )
        #if os(iOS)
        .onTap(onTap)
        #endif
        .frame(height: detailHeight)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { canvasWidth = $0 }
        .help(Self.detailHelp)
    }

    #if os(macOS)
    static let detailHelp = "Click to seek · swipe or ←/→ to pan · drag a chapter edge to retime · double-click to add a chapter · pinch or ⌘-scroll to zoom"
    #else
    static let detailHelp = "Tap to seek · drag to scrub · drag a chapter edge to retime · double-tap to add a chapter · two fingers to pan · pinch to zoom"
    #endif

    private struct ViewportWindow {
        let start: TimeInterval
        let end: TimeInterval
        var duration: TimeInterval { max(end - start, 0) }
    }

    private func viewportWindow() -> ViewportWindow? {
        guard audioDuration > 0, viewportDuration > 0 else { return nil }
        let start = max(0, min(viewportStart, audioDuration))
        let end = max(start, min(start + viewportDuration, audioDuration))
        guard end > start else { return nil }
        return ViewportWindow(start: start, end: end)
    }

    private func drawViewportTimestamps(context: GraphicsContext, size: CGSize) {
        let width = size.width
        let height = size.height

        guard let window = viewportWindow() else { return }

        let intervals = ViewportMath.rulerTickIntervals(
            viewportDuration: window.duration,
            width: Double(width)
        )
        // The editor's ruler: ticks at the bottom edge on multiples of `major`, `caption2`
        // labels at the top, tenths when the label interval is under a second.
        let majorInterval = intervals.major
        let labelInterval = intervals.label

        var tick = ceil(window.start / majorInterval) * majorInterval
        var ticks = Path()
        while tick <= window.end + 0.0001 {
            let x = CGFloat((tick - window.start) / window.duration) * width
            let isLabel = abs((tick / labelInterval).rounded() * labelInterval - tick) < 1e-6
            ticks.move(to: CGPoint(x: x, y: height - (isLabel ? 10 : 5)))
            ticks.addLine(to: CGPoint(x: x, y: height))
            if isLabel {
                context.draw(
                    Text(ViewportMath.clock(tick, tenths: labelInterval < 1))
                        .font(.caption2)
                        .foregroundColor(.secondary),
                    at: CGPoint(x: x + 3, y: 7),
                    anchor: .leading
                )
            }
            tick += majorInterval
        }
        context.stroke(ticks, with: .color(.secondary.opacity(0.6)), lineWidth: 1)
    }

}

extension WaveformView {
    func onMarkerMove(_ action: @escaping (UUID, TimeInterval) -> Void) -> Self {
        var copy = self
        copy.onMarkerMove = action
        return copy
    }

    func onMarkerMoveEnded(_ action: @escaping (UUID) -> Void) -> Self {
        var copy = self
        copy.onMarkerMoveEnded = action
        return copy
    }

    func onAddChapter(_ action: @escaping (TimeInterval) -> Void) -> Self {
        var copy = self
        copy.onAddChapter = action
        return copy
    }

    #if os(iOS)
    func onTap(_ action: @escaping (TimeInterval) -> Void) -> Self {
        var copy = self
        copy.onTap = action
        return copy
    }
    #endif

    func onOverviewSeek(_ action: @escaping (TimeInterval) -> Void) -> Self {
        var copy = self
        copy.onOverviewSeek = action
        return copy
    }

    func onZoom(_ action: @escaping (Double, TimeInterval?) -> Void) -> Self {
        var copy = self
        copy.onZoom = action
        return copy
    }
}

/// Overview bars + chapter tints. Deliberately ignores playhead/viewport so SwiftUI can
/// skip redrawing this layer on every playback tick via `.equatable()`.
private struct OverviewStaticCanvas: View, Equatable {
    let overview: [Float]
    let audioDuration: TimeInterval
    let markers: [WaveformView.Marker]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.audioDuration == rhs.audioDuration
            && lhs.markers == rhs.markers
            && lhs.overview == rhs.overview
    }

    var body: some View {
        Canvas { context, size in
            guard audioDuration > 0 else { return }
            WaveformOverviewStyle.drawRegions(
                WaveformOverviewStyle.regions(from: markers, duration: audioDuration),
                duration: audioDuration, in: context, size: size
            )
            let bars = WaveformSampling.downsample(
                buckets: overview,
                maxBars: max(1, Int(size.width / WaveformOverviewStyle.barPitch))
            )
            WaveformOverviewStyle.drawBars(bars, in: CGRect(origin: .zero, size: size), ctx: context)
        }
    }
}

extension Color {
    /// CastSnip blue (Display P3 0.40, 0.60, 1.00), also the app's AccentColor. Used directly where
    /// the blue must hold even when the system accent overrides the app's, such as the played waveform.
    static let castSnipBlue = Color(.displayP3, red: 0.4, green: 0.6, blue: 1)
}
