//
//  ChapterArtCropSheet.swift
//  CastSnip
//
//  Hand-adjusted chapter art: the candidate's kept original with a crop square to drag
//  (move) and resize from its corners. "Lock 1:1" (on by default) keeps it square, which
//  chapter art is; unlocked, any rectangle is fitted whole on the blurred square. The result
//  goes through the same pick path as a click (undoable in both windows, labelled with the crop).
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import AutoEditChapterArt
import SwiftUI

/// Crop-rectangle math in source pixels (top-left origin), kept separate from the view for tests.
enum CropGeometry {
    static var minimumSide: CGFloat { CGFloat(SquareCropper.minimumHandCropSide) }

    /// `r` moved by `delta`, kept inside `bounds`.
    static func moved(_ r: CGRect, by delta: CGSize, in bounds: CGSize) -> CGRect {
        var o = CGRect(origin: CGPoint(x: r.minX + delta.width, y: r.minY + delta.height), size: r.size)
        o.origin.x = min(max(0, o.minX), max(0, bounds.width - o.width))
        o.origin.y = min(max(0, o.minY), max(0, bounds.height - o.height))
        return o
    }

    enum Corner: CaseIterable { case topLeft, topRight, bottomLeft, bottomRight }

    /// `r` resized by dragging `corner` by `delta` (the opposite corner stays put), at least
    /// `minimumSide`, inside `bounds`, and square when `square`.
    static func resized(_ r: CGRect, corner: Corner, by delta: CGSize, square: Bool, in bounds: CGSize) -> CGRect {
        let left = corner == .topLeft || corner == .bottomLeft, top = corner == .topLeft || corner == .topRight
        // The fixed (opposite) corner, and how far the dragged corner may go from it.
        let fx = left ? r.maxX : r.minX, fy = top ? r.maxY : r.minY
        let roomX = left ? fx : bounds.width - fx, roomY = top ? fy : bounds.height - fy
        var w = r.width + (left ? -delta.width : delta.width)
        var h = r.height + (top ? -delta.height : delta.height)
        let lo = min(minimumSide, roomX, roomY)
        w = min(max(w, lo), roomX)
        h = min(max(h, lo), roomY)
        if square { let s = min(max(w, h), roomX, roomY); w = s; h = s }
        return CGRect(x: left ? fx - w : fx, y: top ? fy - h : fy, width: w, height: h)
    }

    /// A square region centred in a `size` image (the largest that fits).
    static func centredSquare(in size: CGSize) -> CGRect {
        let s = min(size.width, size.height)
        return CGRect(x: (size.width - s) / 2, y: (size.height - s) / 2, width: s, height: s)
    }
}

struct ChapterArtCropSheet: View {
    let image: CGImage
    /// Called with the chosen region (source pixels), or nil when cancelled.
    let done: (CGRect?) -> Void
    @State private var region: CGRect
    @State private var lockSquare = true
    @State private var dragStart: CGRect?

    init(image: CGImage, initial: CGRect, done: @escaping (CGRect?) -> Void) {
        self.image = image
        self.done = done
        _region = State(initialValue: initial)
    }

    /// Where the candidate's automatic square sits in its original, else a centred square.
    static func initialRegion(for c: ArtCandidate, in image: CGImage) -> CGRect {
        let size = CGSize(width: image.width, height: image.height)
        if let p = c.plan, p.mode == .crop, p.sourceWidth == image.width, p.sourceHeight == image.height,
           p.x + p.side <= image.width, p.y + p.side <= image.height {
            return CGRect(x: p.x, y: p.y, width: p.side, height: p.side)
        }
        return CropGeometry.centredSquare(in: size)
    }

    private var size: CGSize { CGSize(width: image.width, height: image.height) }

    var body: some View {
        VStack(spacing: 12) {
            Text("Adjust Crop").font(.headline)
            GeometryReader { geo in
                let scale = min(geo.size.width / size.width, geo.size.height / size.height)
                let shown = CGSize(width: size.width * scale, height: size.height * scale)
                let ox = (geo.size.width - shown.width) / 2, oy = (geo.size.height - shown.height) / 2
                let box = CGRect(x: ox + region.minX * scale, y: oy + region.minY * scale,
                                 width: region.width * scale, height: region.height * scale)
                ZStack(alignment: .topLeading) {
                    Image(decorative: image, scale: 1).resizable().interpolation(.medium)
                        .frame(width: shown.width, height: shown.height).offset(x: ox, y: oy)
                    // Dim outside the crop.
                    Path { p in
                        p.addRect(CGRect(x: ox, y: oy, width: shown.width, height: shown.height))
                        p.addRect(box)
                    }
                    .fill(Color.black.opacity(0.5), style: FillStyle(eoFill: true))
                    .allowsHitTesting(false)
                    Rectangle().stroke(Color.white, lineWidth: 2)
                        .frame(width: box.width, height: box.height).offset(x: box.minX, y: box.minY)
                        .contentShape(Rectangle())
                        .gesture(DragGesture().onChanged { v in
                            let start = dragStart ?? region
                            dragStart = start
                            region = CropGeometry.moved(start, by: CGSize(width: v.translation.width / scale,
                                                                         height: v.translation.height / scale), in: size)
                        }.onEnded { _ in dragStart = nil })
                    ForEach(CropGeometry.Corner.allCases, id: \.self) { corner in
                        handle(corner, box: box, scale: scale)
                    }
                }
            }
            .frame(minWidth: 520, minHeight: 420)
            HStack {
                Toggle("Lock 1:1", isOn: $lockSquare)
                    .onChange(of: lockSquare) { _, locked in
                        if locked { region = CropGeometry.resized(region, corner: .bottomRight, by: .zero, square: true, in: size) }
                    }
                    .help("Keep the crop square (chapter art is square). Unlocked, the selection is fitted on a blurred square.")
                Text("\(Int(region.width))×\(Int(region.height))").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button("Reset") { region = CropGeometry.centredSquare(in: size); lockSquare = true }
                Button("Cancel", role: .cancel) { done(nil) }.keyboardShortcut(.cancelAction)
                Button("Use Crop") { done(region) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(minWidth: 560, minHeight: 520)
    }

    private func handle(_ corner: CropGeometry.Corner, box: CGRect, scale: CGFloat) -> some View {
        let x = corner == .topLeft || corner == .bottomLeft ? box.minX : box.maxX
        let y = corner == .topLeft || corner == .topRight ? box.minY : box.maxY
        return Circle().fill(Color.white).overlay(Circle().stroke(Color.black.opacity(0.5)))
            .frame(width: 12, height: 12)
            .offset(x: x - 6, y: y - 6)
            .gesture(DragGesture().onChanged { v in
                let start = dragStart ?? region
                dragStart = start
                region = CropGeometry.resized(start, corner: corner, by: CGSize(width: v.translation.width / scale,
                                                                              height: v.translation.height / scale),
                                              square: lockSquare, in: size)
            }.onEnded { _ in dragStart = nil })
    }
}
