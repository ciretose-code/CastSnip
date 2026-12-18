//
//  EditPalette.swift
//  CastSnip
//
//  The multitrack editor's colours, in one place so the track lanes, the edit list and the
//  overview strip agree. Chapters use the metadata window's chapter palette
//  (`WaveformView.chapterPalette`): full strength in the lanes, like the chapter list's
//  lozenges, and as tints on the overview (`WaveformOverviewStyle`). Everything else is a muted
//  family around those colours: OKLCH chroma about 0.1 (Eric's chapter colours are 0.13–0.18,
//  the system colours 0.19–0.22), lightness about 0.53 in light appearance and 0.72 in dark,
//  so each colour holds at least 4:1 contrast against the lane background in both.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftUI
import AutoEditKit

enum EditPalette {
    // MARK: Edits

    static func color(_ kind: ReviewEdit.Kind) -> Color { swatch(kind).color }

    static func swatch(_ kind: ReviewEdit.Kind) -> Swatch {
        switch kind {
        case .filler: filler
        case .falseStart: falseStart
        case .repeatPhrase: repeatPhrase
        case .noise: noise
        case .cough: cough
        case .pop: pop
        case .manual: manual
        case .flaggedWord: flaggedWord
        case .restart: restart
        case .editCue: editCue
        case .contentTrim: contentTrim
        }
    }

    static let filler = Swatch(light: 0xB0651F, dark: 0xE29352)        // ochre
    static let falseStart = Swatch(light: 0x6D5398, dark: 0xA98ED9)    // violet
    static let repeatPhrase = Swatch(light: 0x994B6C, dark: 0xD784A5)  // plum
    static let noise = Swatch(light: 0x707836, dark: 0xA3AC69)         // olive
    static let cough = Swatch(light: 0x008287, dark: 0x4FB7BC)         // teal
    /// Orchid sits between violet and plum. Its higher OKLCH chroma of about 0.14
    /// helps distinguish it from both.
    static let pop = Swatch(light: 0x974B96, dark: 0xD383D1)           // orchid
    static let manual = Swatch(light: 0x1171A0, dark: 0x5BAEE1)        // cerulean
    /// Flagged words (review only, never applied by the pass): a signal crimson, plus a flag icon.
    static let flaggedWord = Swatch(light: 0xB8304F, dark: 0xF07890)   // crimson
    /// Content pass (long restarts, edit cues, content sections): review only, mute both tracks.
    static let restart = Swatch(light: 0x3C7C50, dark: 0x72B884)       // forest
    static let editCue = Swatch(light: 0x8C6A2A, dark: 0xC9A562)       // bronze
    static let contentTrim = Swatch(light: 0x5E6E80, dark: 0x98A8BA)   // slate

    // MARK: Timeline

    /// Removed time (tightened pauses, joins) and rejections: brick, from the chapter red.
    static let cut = dynamic(light: 0xA74639, dark: 0xDD7767)
    /// The diagonal slashes over removed time (tightened pauses and cuts): a gray lighter than
    /// the gray wash behind them, clear of the brick that marks rejections and joins.
    static let slash = dynamic(light: 0xE2E2E2, dark: 0xA6A6A6)
    /// How strongly the one gray (`silence`) washes a muted span, and a removed one (a cut,
    /// where there is no waveform to show). Overlapping spans are filled once, so they don't darken.
    static let mutedWash = 0.28
    static let removedWash = 0.5
    static let silence = dynamic(light: 0x717171, dark: 0x868686)
    /// Drag selection: a muted CastSnip blue, like the overview's viewport frame.
    static let selection = dynamic(light: 0x547BB5, dark: 0x77A0DC)
    static let moved = dynamic(light: 0x515685, dark: 0x9097CA)        // dusky indigo
    /// Inserted room: sand, an empty-space neutral.
    static let room = dynamic(light: 0x90856F, dark: 0xA89D86)
    /// Solo highlight in the track gutter: orchid, so it can't be mistaken for the chapter
    /// palette's amber (pending chapters) or the track colour.
    static let solo = dynamic(light: 0xB5477F, dark: 0xE283B4)

    /// Track waveforms: A is the CastSnip blue of the playing-chapter speaker icon, B the launch
    /// screen's orange for track B (`Lane.b`). B used to be the chapter palette's green, which is
    /// also the accepted-chapter colour and chapter 2's tint.
    static let trackA = Color.castSnipBlue
    static let trackB = Color.orange
    /// Track A as RGBA, for off-main CG drawing (the Finish waveform strokes).
    @MainActor static var trackRGBA: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        let c = WaveformDetailRenderer.rgba(trackA)
        return (c.r, c.g, c.b, c.a)
    }
    static func track(_ t: Int) -> Color { t == 0 ? trackA : trackB }
    /// Track colour for text (the gutter label, the file name): system orange is only about
    /// 2.3:1 on a light background, so B's text uses a deeper orange there (about 4.6:1) and
    /// the system orange in dark.
    static func trackText(_ t: Int) -> Color {
        t == 0 ? trackA : dynamic(light: 0xB35F00, dark: 0xFF9F0A)
    }

    // MARK: Chapters

    /// Accepted chapters in lists and chips: the chapter palette's green.
    static let chapterAccepted = WaveformView.chapterPalette[1]
    /// Suggested (pending) chapters in lists: amber, distinct from accepted green.
    static let chapterPending = dynamic(light: 0xBD871C, dark: 0xDEA645)
    static let chapterRejected = silence
    static let chapter = chapterAccepted

    /// Status colour for chapter list icons.
    static func chapter(_ status: ChapterMark.Status) -> Color {
        switch status {
        case .pending: chapterPending
        case .accepted: chapterAccepted
        case .rejected: chapterRejected
        }
    }

    /// A chapter mark in the lanes: its chapter's palette colour at full strength (as in the
    /// metadata window's chapter list), grey once rejected.
    static func laneChapter(colorIndex: Int, status: ChapterMark.Status) -> Color {
        status == .rejected ? chapterRejected : WaveformView.chapterColor(at: colorIndex)
    }

    /// Flag label colour on a palette colour: black on light fills (amber), else white.
    static func chapterLabel(colorIndex: Int, status: ChapterMark.Status) -> Color {
        guard status != .rejected else { return .white }
        let c = WaveformView.chapterColor(at: colorIndex).resolve(in: EnvironmentValues())
        let luminance = 0.2126 * c.linearRed + 0.7152 * c.linearGreen + 0.0722 * c.linearBlue
        // contrast with white vs with black: (1.05)/(L+0.05) vs (L+0.05)/0.05
        return 1.05 / (Double(luminance) + 0.05) >= (Double(luminance) + 0.05) / 0.05 ? .white : .black.opacity(0.85)
    }

    // MARK: Helpers

    /// An sRGB colour pair that switches with the light/dark appearance. The hex values are kept
    /// so tests can check the palette without resolving AppKit colours.
    struct Swatch: Equatable {
        let light: UInt32
        let dark: UInt32
        let color: Color

        init(light: UInt32, dark: UInt32) {
            self.light = light
            self.dark = dark
            color = EditPalette.dynamic(light: light, dark: dark)
        }

        static func == (a: Swatch, b: Swatch) -> Bool { a.light == b.light && a.dark == b.dark }
    }

    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(platformColor: .dynamic(light: .srgb(light), dark: .srgb(dark)))
    }
}
