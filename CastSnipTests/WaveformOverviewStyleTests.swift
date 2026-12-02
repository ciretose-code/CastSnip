//
//  WaveformOverviewStyleTests.swift
//  CastSnipTests
//
//  The overview look shared by the metadata window and the multitrack editor:
//  chapter regions, palette colours, suggestion boundaries and bar heights.
//

import Foundation
import Testing
import AutoEditKit
@testable import CastSnip

struct WaveformOverviewStyleTests {
    private typealias Style = WaveformOverviewStyle

    private func mark(_ time: Double, _ status: ChapterMark.Status, id: UUID = UUID()) -> Style.PlacedMark {
        .init(id: id, time: time, status: status)
    }

    @Test func metadataRegionsFollowMarkersAndPalette() {
        let chapters = [
            Chapter(title: "Intro", startTime: 0, endTime: 4000),
            Chapter(title: "Interview", startTime: 4000, endTime: 10_000),
        ]
        let markers = WaveformView.makeMarkers(from: chapters, selectedID: chapters[1].id)
        let regions = Style.regions(from: markers, duration: 10)
        #expect(regions == [
            .init(start: 0, end: 4, colorIndex: 0),
            .init(start: 4, end: 10, colorIndex: 1, isSelected: true),
        ])
        #expect(regions.map(\.color) == markers.map(\.color))
    }

    @Test func acceptedChaptersBecomeRegionsWithALeadingIntro() {
        let a = UUID(), b = UUID()
        let result = Style.editorChapters([mark(40, .accepted, id: b), mark(10, .accepted, id: a)], duration: 60, selectedID: b)
        #expect(result.regions == [
            .init(start: 0, end: 10, colorIndex: 0),
            .init(start: 10, end: 40, colorIndex: 1),
            .init(start: 40, end: 60, colorIndex: 2, isSelected: true),
        ])
        #expect(result.boundaries.isEmpty)
    }

    @Test func chapterAtZeroNeedsNoIntro() {
        let result = Style.editorChapters([mark(0, .accepted), mark(30, .accepted)], duration: 60, selectedID: nil)
        #expect(result.regions.map(\.colorIndex) == [0, 1])
        #expect(result.regions.map(\.start) == [0, 30])
    }

    @Test func coloursWrapAroundThePalette() {
        let marks = (0..<6).map { mark(Double($0) * 10, .accepted) }
        let result = Style.editorChapters(marks, duration: 60, selectedID: nil)
        let count = WaveformView.chapterPalette.count
        #expect(result.regions[count].color == WaveformView.chapterPalette[0])
        #expect(result.regions[count + 1].color == WaveformView.chapterPalette[1])
    }

    @Test func pendingMarksAreDashedBoundariesInTheirRegionsColour() {
        let p = UUID()
        let result = Style.editorChapters([mark(0, .accepted), mark(20, .accepted), mark(35, .pending, id: p)], duration: 60, selectedID: p)
        #expect(result.regions.count == 2)   // a suggestion doesn't split a region
        #expect(result.boundaries == [.init(id: p, time: 35, kind: .pending, colorIndex: 1, isSelected: true)])
    }

    @Test func onlySuggestionsLeaveTheStripUncoloured() {
        let result = Style.editorChapters([mark(15, .pending), mark(30, .pending)], duration: 60, selectedID: nil)
        #expect(result.regions.isEmpty)
        #expect(result.boundaries.map(\.kind) == [.pending, .pending])
        #expect(result.boundaries.map(\.colorIndex) == [0, 0])
    }

    @Test func rejectedMarksAreHiddenUnlessSelected() {
        let r = UUID()
        let marks = [mark(0, .accepted), mark(25, .rejected, id: r)]
        #expect(Style.editorChapters(marks, duration: 60, selectedID: nil).boundaries.isEmpty)
        let selected = Style.editorChapters(marks, duration: 60, selectedID: r)
        #expect(selected.boundaries.map(\.kind) == [.rejected])
        #expect(selected.regions.count == 1)
    }

    @Test func noDurationMeansNothingToDraw() {
        let result = Style.editorChapters([mark(5, .accepted)], duration: 0, selectedID: nil)
        #expect(result.regions.isEmpty && result.boundaries.isEmpty)
    }

    @Test func marksPastTheEndAreClamped() {
        let result = Style.editorChapters([mark(0, .accepted), mark(90, .accepted)], duration: 60, selectedID: nil)
        #expect(result.regions.last == .init(start: 60, end: 60, colorIndex: 1))
    }

    @Test func barSamplesUseThePeakAcrossTracks() {
        let bars = Style.barSamples(fromMinMax: [[-0.2, 0.1, -0.05, 0.4], [-0.1, 0.1]])
        #expect(bars.count == 2)
        #expect(bars[0] == [0.5, 1])
        #expect(bars[1] == [0.25])
    }

    @Test func silentTracksStayZero() {
        #expect(Style.barSamples(fromMinMax: [[0, 0, 0, 0]]) == [[0, 0]])
        #expect(Style.barSamples(fromMinMax: [[]]) == [[]])
    }

    @Test func colorIndicesMatchTheOverviewRegions() {
        let intro = UUID(), welcome = UUID(), news = UUID(), suggestion = UUID(), early = UUID(), rejected = UUID()
        let marks = [mark(2, .pending, id: early), mark(10, .accepted, id: welcome), mark(25, .pending, id: suggestion),
                     mark(40, .accepted, id: news), mark(50, .rejected, id: rejected)]
        let indices = Style.colorIndices(marks, duration: 60)
        // a leading Intro region takes index 0, so the first accepted mark is 1
        #expect(indices[welcome] == 1 && indices[news] == 2)
        #expect(indices[early] == 0 && indices[suggestion] == 1 && indices[rejected] == 2)
        let boundaries = Style.editorChapters(marks, duration: 60, selectedID: rejected).boundaries
        for b in boundaries { #expect(indices[b.id] == b.colorIndex) }
        // starting at 0:00: no Intro region
        #expect(Style.colorIndices([mark(0, .accepted, id: intro)], duration: 60)[intro] == 0)
        #expect(Style.colorIndices(marks, duration: 0).isEmpty)
    }

    @Test func editPaletteKindsAreDistinct() {
        let swatches = ReviewEdit.Kind.allCases.map(EditPalette.swatch)
        #expect(Set(swatches.map(\.light)).count == swatches.count)
        #expect(Set(swatches.map(\.dark)).count == swatches.count)
    }
}
