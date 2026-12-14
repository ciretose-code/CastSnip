import Testing
import Foundation
import SwiftUI
@testable import CastSnip

struct EditorSplitStoreTests {

    @Test func missingKeyUsesTheDefaultFraction() {
        let defaults = isolatedDefaults()
        #expect(EditorSplitStore.load(from: defaults) == EditorSplitStore.defaultFraction)
        #expect(EditorSplitStore.defaultFraction == 0.5)
    }

    @Test func savedFractionReloadsOnANewStore() {
        let defaults = isolatedDefaults()
        EditorSplitStore.save(0.35, to: defaults)
        #expect(EditorSplitStore.load(from: defaults) == 0.35)
    }

    @Test func fractionsBelowTheMinimumClampUp() {
        #expect(EditorSplitStore.clamp(0.01) == EditorSplitStore.minimumFraction)
        #expect(EditorSplitStore.clamp(-2) == EditorSplitStore.minimumFraction)
        #expect(EditorSplitStore.minimumFraction == 0.2)
    }

    @Test func fractionsAboveTheMaximumClampDown() {
        #expect(EditorSplitStore.clamp(0.99) == EditorSplitStore.maximumFraction)
        #expect(EditorSplitStore.clamp(4) == EditorSplitStore.maximumFraction)
        #expect(EditorSplitStore.maximumFraction == 0.8)
    }

    @Test func nonFiniteFractionsFallBackToTheDefault() {
        #expect(EditorSplitStore.clamp(.nan) == EditorSplitStore.defaultFraction)
        #expect(EditorSplitStore.clamp(.infinity) == EditorSplitStore.defaultFraction)
    }

    @Test func savePersistsTheClampedValue() {
        let defaults = isolatedDefaults()
        EditorSplitStore.save(1.5, to: defaults)
        #expect(EditorSplitStore.load(from: defaults) == EditorSplitStore.maximumFraction)
    }

    @Test func fractionFromPaneHeightsUsesChapterShare() {
        #expect(EditorSplitStore.fraction(chapterHeight: 120, totalHeight: 400) == 0.3)
        #expect(EditorSplitStore.fraction(chapterHeight: 10, totalHeight: 400) == EditorSplitStore.minimumFraction)
        #expect(EditorSplitStore.fraction(chapterHeight: 100, totalHeight: 0) == EditorSplitStore.defaultFraction)
    }

    private func isolatedDefaults() -> UserDefaults {
        let suite = "CastSnip.EditorSplitStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}

// MultitrackEditorView.swift (the edit list width and ChipWrap) is not in the iPad target,
// and ChipWrapTests hosts the layout in an AppKit hosting controller.
#if os(macOS)
struct EditListWidthTests {
    @Test func wideWindowOpensALittleOverHalf() {
        #expect(MultitrackEditorView.editListOpeningWidth(windowWidth: 1600) == 1600 * 0.55)
    }

    @Test func narrowerWindowLeavesTheEditorItsMinimum() {
        #expect(MultitrackEditorView.editListOpeningWidth(windowWidth: 1100) == 460)
    }

    @Test func smallOrUnknownWindowKeepsTheDefault() {
        #expect(MultitrackEditorView.editListOpeningWidth(windowWidth: 700) == 300)
        #expect(MultitrackEditorView.editListOpeningWidth(windowWidth: 0) == 300)
    }
}

@MainActor
struct ChipWrapTests {
    private var chips: NSHostingController<some View> {
        NSHostingController(rootView: ChipWrap {
            ForEach(0..<8, id: \.self) { _ in Color.clear.frame(width: 100, height: 20) }
        })
    }

    @Test func narrowestWidthIsOneChipNotOneRow() {
        #expect(chips.sizeThatFits(in: CGSize(width: 0, height: 0)).width == 100)
    }

    @Test func chipsWrapInsideTheColumn() {
        let size = chips.sizeThatFits(in: CGSize(width: 320, height: 1000))
        #expect(size.width == 320)
        #expect(size.height > 20)
    }
}
#endif
