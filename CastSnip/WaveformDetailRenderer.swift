//
//  WaveformDetailRenderer.swift
//  CastSnip
//
//  The detail waveform's drawing and hit-testing, shared by the Mac's AppKit surface
//  (mouse, scroll wheel, magnify) and the iPad's UIKit surface (tap, drag, pinch, two-finger
//  pan). Core Animation: bake a wide strip once, scroll layers while playing, live markers,
//  playhead and played wash overlays.
//

import QuartzCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct WaveformDetailModel: Equatable {
    var viewportStart: TimeInterval
    var viewportDuration: TimeInterval
    var currentTime: TimeInterval
    var isPlaying: Bool
    var audioDuration: TimeInterval
    var overview: [Float]
    var overviewBucketDuration: TimeInterval
    var tiles: [Int: [Float]]
    var markers: [WaveformView.Marker]
    var followEpoch: Int
    /// While playing, scroll the strip with the playhead. After a user pan this is false
    /// and the strip stays anchored to `viewportStart`.
    var followsPlayhead: Bool
    /// Source file and normalization scale, for per-pixel peaks at tight zooms.
    var fileURL: URL? = nil
    var peakScale: Float = 0

    static let empty = WaveformDetailModel(
        viewportStart: 0,
        viewportDuration: 10,
        currentTime: 0,
        isPlaying: false,
        audioDuration: 0,
        overview: [],
        overviewBucketDuration: 0,
        tiles: [:],
        markers: [],
        followEpoch: 0,
        followsPlayhead: true
    )

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.viewportStart == rhs.viewportStart
            && lhs.viewportDuration == rhs.viewportDuration
            && lhs.currentTime == rhs.currentTime
            && lhs.isPlaying == rhs.isPlaying
            && lhs.audioDuration == rhs.audioDuration
            && lhs.overviewBucketDuration == rhs.overviewBucketDuration
            && lhs.overview == rhs.overview
            && lhs.tiles.keys.sorted() == rhs.tiles.keys.sorted()
            && lhs.tiles.allSatisfy { rhs.tiles[$0.key] == $0.value }
            && lhs.markers == rhs.markers
            && lhs.followEpoch == rhs.followEpoch
            && lhs.followsPlayhead == rhs.followsPlayhead
            && lhs.fileURL == rhs.fileURL
            && lhs.peakScale == rhs.peakScale
    }
}

/// Where a point in the detail waveform lands: a time, or a draggable chapter boundary.
/// Pure geometry, the same for the mouse and for touch (touch uses a larger grab distance).
enum WaveformDetailHitTest {
    /// The Mac's mouse grab distance (points) for a chapter boundary.
    static let mouseGrabDistance: CGFloat = 6
    /// A finger needs a bigger target.
    static let touchGrabDistance: CGFloat = 22

    static func time(atX x: CGFloat, width: CGFloat, model: WaveformDetailModel) -> TimeInterval? {
        ViewportMath.seekTime(
            x: Double(x),
            width: Double(width),
            viewportStart: model.viewportStart,
            viewportDuration: model.viewportDuration,
            audioDuration: model.audioDuration
        )
    }

    /// The nearest unlocked, visible marker within `grabDistance` of `x`.
    static func marker(nearX x: CGFloat, width: CGFloat, model: WaveformDetailModel,
                       grabDistance: CGFloat) -> WaveformView.Marker? {
        guard width > 0, model.viewportDuration > 0 else { return nil }
        let windowStart = model.viewportStart
        let windowDuration = model.viewportDuration
        return model.markers
            .filter { !$0.isLocked && $0.time >= windowStart && $0.time <= windowStart + windowDuration }
            .map { marker -> (WaveformView.Marker, CGFloat) in
                let mx = CGFloat((marker.time - windowStart) / windowDuration) * width
                return (marker, abs(mx - x))
            }
            .filter { $0.1 <= grabDistance }
            .min(by: { $0.1 < $1.1 })?
            .0
    }
}

/// Owns the layers and the strip bake. The host view gives it a root layer, its bounds and
/// scale, and forwards gestures; the renderer does the rest.
@MainActor
final class WaveformDetailRenderer {
    let rootLayer = CALayer()
    private let contentLayer = CALayer()
    private let waveformLayer = CALayer()
    private let markersLayer = CALayer()
    private let playheadLayer = CAShapeLayer()

    private(set) var model = WaveformDetailModel.empty
    var bounds: CGRect = .zero
    /// The host's current backing scale (asked at each bake, as the Mac view always did).
    var scaleProvider: () -> CGFloat = { 2 }
    private var scale: CGFloat { scaleProvider() }

    private var stripStart: TimeInterval = 0
    private var stripDuration: TimeInterval = 0
    private var stripPixelWidth: CGFloat = 0
    private var bakeGeneration = 0
    private var bakeTask: Task<Void, Never>?
    private var lastBakeKey: BakeKey?
    private var displayLink: CADisplayLink?
    private let displayLinkTarget = DisplayLinkProxy()
    /// Makes a display link for the host (the Mac asks its view; iPad makes a CADisplayLink).
    private let makeDisplayLink: (DisplayLinkProxy, Selector) -> CADisplayLink

    /// The marker being dragged: its strip isn't rebaked while the handle follows the drag.
    var dragMarkerID: UUID?

    private struct MarkerDrag {
        let startTime: TimeInterval
        let startX: CGFloat
        let secondsPerPoint: TimeInterval
        let timeRange: ClosedRange<TimeInterval>
        var lastX: CGFloat
    }

    private var markerDrag: MarkerDrag?

    private struct BakeKey: Equatable {
        var stripStart: TimeInterval
        var stripDuration: TimeInterval
        var viewWidth: CGFloat
        var viewHeight: CGFloat
        var scale: CGFloat
        var overviewCount: Int
        var tileKeys: [Int]
        var fine: Bool
        var fileURL: URL?
        var peakScale: Float
        var markerIDs: [UUID]
        var markerTimes: [TimeInterval]
        var selectedID: UUID?
        var audioDuration: TimeInterval
        var viewportDuration: TimeInterval

        /// Fields that must trigger a rebake even while playback is scrolling the strip.
        func matchesStructure(of model: WaveformDetailModel, bounds: CGRect, scale: CGFloat) -> Bool {
            viewWidth == bounds.width
                && viewHeight == bounds.height
                && self.scale == scale
                && overviewCount == model.overview.count
                && tileKeys == model.tiles.keys.sorted()
                && fine == (model.viewportDuration <= WaveformStripBaker.maxFineViewport && model.fileURL != nil)
                && fileURL == model.fileURL
                && peakScale == model.peakScale
                && markerIDs == model.markers.map(\.id)
                && markerTimes == model.markers.map(\.time)
                && selectedID == model.markers.first(where: \.isSelected)?.id
                && audioDuration == model.audioDuration
                && viewportDuration == model.viewportDuration
        }
    }

    init(makeDisplayLink: @escaping (DisplayLinkProxy, Selector) -> CADisplayLink) {
        self.makeDisplayLink = makeDisplayLink
        rootLayer.backgroundColor = PlatformColor.clear.cgColor
        // Clip the 3× scroll strip (and overlays) to the view so they never paint
        // under the leading inspector / artwork.
        rootLayer.masksToBounds = true

        contentLayer.masksToBounds = true
        waveformLayer.contentsGravity = .resize
        markersLayer.masksToBounds = true
        // The editor's playhead: a red 1.5 pt bar. No cap, no played wash.
        playheadLayer.fillColor = nil
        playheadLayer.strokeColor = Self.rgba(.red).cg
        playheadLayer.lineWidth = 1.5

        rootLayer.addSublayer(contentLayer)
        contentLayer.addSublayer(waveformLayer)
        rootLayer.addSublayer(markersLayer)
        rootLayer.addSublayer(playheadLayer)

        displayLinkTarget.handler = { [weak self] in
            self?.displayLinkFired()
        }
    }

    func invalidate() {
        bakeTask?.cancel()
        stopDisplayLink()
    }

    /// The host laid out: new bounds (and possibly a new backing scale).
    func layout(bounds: CGRect) {
        self.bounds = bounds
        let scale = self.scale
        contentLayer.contentsScale = scale
        waveformLayer.contentsScale = scale
        markersLayer.contentsScale = scale
        playheadLayer.contentsScale = scale
        requestBakeIfNeeded(force: false)
        updateChrome()
    }

    func applyModel(_ newModel: WaveformDetailModel) {
        let playingChanged = newModel.isPlaying != model.isPlaying
        let epochChanged = newModel.followEpoch != model.followEpoch
        // Zoom / fit changes strip density — must rebake even while the playhead is scrolling.
        let viewportDurationChanged = newModel.viewportDuration != model.viewportDuration
        model = newModel
        if playingChanged {
            if model.isPlaying {
                startDisplayLink()
            } else {
                stopDisplayLink()
            }
        }
        // Skip strip rebake while dragging a marker — live markersLayer tracks the handle.
        if dragMarkerID == nil {
            let force = viewportDurationChanged || (epochChanged && model.isPlaying)
            requestBakeIfNeeded(force: force)
        }
        updateChrome()
    }

    // MARK: - Hit testing

    func time(atX x: CGFloat) -> TimeInterval? {
        WaveformDetailHitTest.time(atX: x, width: bounds.width, model: model)
    }

    func marker(nearX x: CGFloat, grabDistance: CGFloat) -> WaveformView.Marker? {
        WaveformDetailHitTest.marker(nearX: x, width: bounds.width, model: model, grabDistance: grabDistance)
    }

    /// Captures the nearest grabbable marker and the starting viewport's scale and limits.
    @discardableResult
    func beginMarkerDrag(nearX x: CGFloat, grabDistance: CGFloat) -> UUID? {
        guard let marker = marker(nearX: x, grabDistance: grabDistance),
              let firstTime = time(atX: 0),
              let lastTime = time(atX: bounds.width)
        else {
            dragMarkerID = nil
            markerDrag = nil
            return nil
        }
        dragMarkerID = marker.id
        markerDrag = MarkerDrag(
            startTime: marker.time,
            startX: x,
            secondsPerPoint: model.viewportDuration / Double(bounds.width),
            timeRange: firstTime...lastTime,
            lastX: x
        )
        return marker.id
    }

    /// Returns a marker update for horizontal movement using the geometry at the start of the drag.
    func markerDragTime(atX x: CGFloat) -> TimeInterval? {
        guard dragMarkerID != nil, var drag = markerDrag, x != drag.lastX else { return nil }
        drag.lastX = x
        markerDrag = drag
        let time = drag.startTime + Double(x - drag.startX) * drag.secondsPerPoint
        return min(max(time, drag.timeRange.lowerBound), drag.timeRange.upperBound)
    }

    // MARK: - Bake

    /// Center of the visible window — strip bakes track the fixed viewport, not the playhead.
    private var stripAnchor: TimeInterval {
        model.viewportStart + model.viewportDuration / 2
    }

    func requestBakeIfNeeded(force: Bool) {
        let bounds = self.bounds
        guard bounds.width > 1, bounds.height > 1, model.audioDuration > 0, model.viewportDuration > 0 else { return }
        guard !model.overview.isEmpty else { return }

        // While playing, keep the existing strip until the anchor nears an edge.
        // Follow mode anchors on the playhead; a detached pan anchors on the visible
        // window so playback ticks do not rebake or yank the strip back.
        if model.isPlaying, !force, waveformLayer.contents != nil, stripDuration > 0,
           let last = lastBakeKey, last.matchesStructure(of: model, bounds: bounds, scale: scale) {
            let needsPrefetch = WaveformStripMath.needsPrefetch(
                currentTime: stripAnchor,
                stripStart: stripStart,
                stripDuration: stripDuration
            )
            if !needsPrefetch { return }
        }

        let scale = self.scale
        let anchor = stripAnchor
        let stripWindow = WaveformStripMath.stripWindow(
            anchorTime: anchor,
            viewportDuration: model.viewportDuration,
            audioDuration: model.audioDuration
        )
        let key = BakeKey(
            stripStart: stripWindow.start,
            stripDuration: stripWindow.duration,
            viewWidth: bounds.width,
            viewHeight: bounds.height,
            scale: scale,
            overviewCount: model.overview.count,
            tileKeys: model.tiles.keys.sorted(),
            fine: model.viewportDuration <= WaveformStripBaker.maxFineViewport && model.fileURL != nil,
            fileURL: model.fileURL,
            peakScale: model.peakScale,
            markerIDs: model.markers.map(\.id),
            markerTimes: model.markers.map(\.time),
            selectedID: model.markers.first(where: \.isSelected)?.id,
            audioDuration: model.audioDuration,
            viewportDuration: model.viewportDuration
        )
        guard force || lastBakeKey != key else { return }

        lastBakeKey = key
        bakeGeneration += 1
        let token = bakeGeneration
        // Same time→x scale as the live markers and playhead (view width per viewport), so a
        // strip clamped at the file's ends (shorter than 3 viewports) still lines up with them.
        let stripPixelWidth = CGFloat(stripWindow.duration / model.viewportDuration) * bounds.width
        let size = CGSize(width: stripPixelWidth, height: bounds.height)
        let markers = Self.markerDTOs(from: model.markers)
        let input = WaveformStripBaker.Input(
            size: size,
            scale: scale,
            stripStart: stripWindow.start,
            stripDuration: stripWindow.duration,
            audioDuration: model.audioDuration,
            overview: model.overview,
            overviewBucketDuration: model.overviewBucketDuration,
            tiles: model.tiles,
            markers: markers,
            fineURL: model.viewportDuration <= WaveformStripBaker.maxFineViewport ? model.fileURL : nil,
            peakScale: model.peakScale,
            stroke: (EditPalette.trackRGBA.r, EditPalette.trackRGBA.g, EditPalette.trackRGBA.b, 0.85)
        )

        let stripStart = stripWindow.start
        let stripDuration = stripWindow.duration
        let height = bounds.height
        // A newer bake supersedes this one: cancel it so a fine-peak read stops decoding.
        bakeTask?.cancel()
        bakeTask = Task.detached(priority: .userInitiated) {
            let image = WaveformStripBaker.bake(input)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                self?.finishBake(
                    image: image,
                    token: token,
                    stripStart: stripStart,
                    stripDuration: stripDuration,
                    stripPixelWidth: stripPixelWidth,
                    height: height
                )
            }
        }
    }

    private func finishBake(
        image: CGImage?,
        token: Int,
        stripStart: TimeInterval,
        stripDuration: TimeInterval,
        stripPixelWidth: CGFloat,
        height: CGFloat
    ) {
        guard token == bakeGeneration, let image else { return }
        self.stripStart = stripStart
        self.stripDuration = stripDuration
        self.stripPixelWidth = stripPixelWidth
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        waveformLayer.contents = image
        waveformLayer.frame = CGRect(x: 0, y: 0, width: stripPixelWidth, height: height)
        contentLayer.frame = bounds
        CATransaction.commit()
        updateChrome()
    }

    /// A marker's color as Core Graphics components.
    static func rgba(_ color: Color) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat, cg: CGColor) {
        #if os(macOS)
        let ns = NSColor(color)
        let rgb = ns.usingColorSpace(.deviceRGB) ?? ns
        #else
        let rgb = UIColor(color)
        #endif
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        rgb.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (r, g, b, a, rgb.cgColor)
    }

    private static func markerDTOs(from markers: [WaveformView.Marker]) -> [WaveformStripBaker.MarkerDTO] {
        markers.map { marker in
            let c = rgba(marker.color)
            return WaveformStripBaker.MarkerDTO(
                time: marker.time,
                end: marker.end,
                red: c.r,
                green: c.g,
                blue: c.b,
                alpha: c.a,
                isSelected: marker.isSelected,
                isLocked: marker.isLocked,
                lineWidth: marker.lineWidth
            )
        }
    }

    // MARK: - Chrome (offset, markers, wash, playhead)

    func updateChrome() {
        let width = bounds.width
        let height = bounds.height
        guard width > 1, height > 1 else { return }

        let playheadX: CGFloat
        if let x = ViewportMath.playheadX(
            time: model.currentTime,
            viewportStart: model.viewportStart,
            viewportDuration: model.viewportDuration,
            audioDuration: model.audioDuration,
            width: Double(width)
        ) {
            playheadX = CGFloat(x)
        } else {
            playheadX = -10
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.frame = bounds
        if stripDuration > 0, stripPixelWidth > 0, model.viewportDuration > 0 {
            // Place the strip by *time* at the current zoom, exactly where the markers and
            // playhead are. While a rebake after a zoom is pending the old image is stretched
            // to the new scale, so the chapter tints never drift from their handles.
            let pointsPerSecond = width / CGFloat(model.viewportDuration)
            waveformLayer.frame = CGRect(
                x: CGFloat(stripStart - model.viewportStart) * pointsPerSecond,
                y: 0,
                width: CGFloat(stripDuration) * pointsPerSecond,
                height: height
            )
        }
        updateMarkersLayer(width: width, height: height)
        updatePlayheadPath(at: playheadX, height: height)
        CATransaction.commit()
    }

    private func updateMarkersLayer(width: CGFloat, height: CGFloat) {
        markersLayer.frame = bounds
        markersLayer.sublayers?.forEach { $0.removeFromSuperlayer() }

        for marker in model.markers {
            guard let xDouble = ViewportMath.markerLayoutX(
                time: marker.time,
                viewportStart: model.viewportStart,
                viewportDuration: model.viewportDuration,
                audioDuration: model.audioDuration,
                width: Double(width)
            ) else { continue }
            let x = CGFloat(xDouble)
            let cg = Self.rgba(marker.color).cg
            let lineWidth: CGFloat = marker.isSelected ? 3 : marker.lineWidth

            let line = CAShapeLayer()
            let linePath = CGMutablePath()
            linePath.move(to: CGPoint(x: x, y: 0))
            linePath.addLine(to: CGPoint(x: x, y: height))
            line.path = linePath
            line.strokeColor = cg
            line.fillColor = nil
            line.lineWidth = lineWidth
            line.contentsScale = markersLayer.contentsScale
            line.frame = bounds
            markersLayer.addSublayer(line)

            guard !marker.isLocked else { continue }
            let handle = CALayer()
            handle.backgroundColor = cg
            handle.frame = CGRect(x: x - 4, y: height - 18, width: 8, height: 16)
            handle.cornerRadius = 1
            handle.contentsScale = markersLayer.contentsScale
            markersLayer.addSublayer(handle)
        }
    }

    private func updatePlayheadPath(at x: CGFloat, height: CGFloat) {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: x, y: 0))
        path.addLine(to: CGPoint(x: x, y: height))
        playheadLayer.path = path
        playheadLayer.frame = bounds
    }

    /// Moves a dragged marker right away (before the model round-trips through SwiftUI).
    func applyOptimisticMarkerTime(_ id: UUID, time: TimeInterval) {
        guard let index = model.markers.firstIndex(where: { $0.id == id }) else { return }
        let old = model.markers[index]
        model.markers[index] = WaveformView.Marker(
            id: old.id,
            time: time,
            color: old.color,
            lineWidth: old.lineWidth,
            label: old.label,
            end: old.end,
            isSelected: old.isSelected,
            isHidden: old.isHidden,
            isLocked: old.isLocked
        )
        updateChrome()
    }

    // MARK: - Display link

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = makeDisplayLink(displayLinkTarget, #selector(DisplayLinkProxy.fire(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func displayLinkFired() {
        guard model.isPlaying else { return }
        // Time is pushed from SwiftUI; chrome only. Prefetch checked on apply/layout.
        if WaveformStripMath.needsPrefetch(
            currentTime: model.currentTime,
            stripStart: stripStart,
            stripDuration: stripDuration
        ) {
            requestBakeIfNeeded(force: false)
        }
        updateChrome()
    }
}

final class DisplayLinkProxy: NSObject {
    var handler: (() -> Void)?

    @objc func fire(_ link: CADisplayLink) {
        handler?()
    }
}
