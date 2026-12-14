//
//  PadMultitrackTests.swift
//  CastSnipTests
//
//  The multitrack editor's views build and lay out on the Mac and on iPad.
//

import Foundation
import SwiftUI
import Testing
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import CastSnip

@MainActor
struct PadMultitrackTests {
    private func editor(_ model: MultitrackEditorModel) -> MultitrackEditorView {
        MultitrackEditorView(model: model, windowWidth: 1180, openInEditor: { _, _ in }, close: {})
    }

    @Test func emptyEditorLaysOut() {
        let size = CGSize(width: 1180, height: 820)
        #if os(macOS)
        let host = NSHostingController(rootView: editor(MultitrackEditorModel()))
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.layoutSubtreeIfNeeded()
        #else
        let host = UIHostingController(rootView: editor(MultitrackEditorModel()))
        host.view.frame = CGRect(origin: .zero, size: size)
        host.view.layoutIfNeeded()
        #endif
        let fitted = host.sizeThatFits(in: size)
        #expect(fitted.width > 0 && fitted.height > 0)
    }

    #if os(macOS)
    @Test func macEditorKeepsItsMinimumSize() {
        // NSHostingController.sizeThatFits(in: .zero) reports 0×0 for this view.
        // Use the hosting view's layout to measure its fitting size.
        let host = NSHostingView(rootView: editor(MultitrackEditorModel()))
        host.layoutSubtreeIfNeeded()
        let fitted = host.fittingSize
        #expect(fitted.width >= MultitrackEditorView.editorMinimumWidth)
        #expect(fitted.height >= 520)
    }
    #endif

    #if os(iOS)
    @Test func exportActionsSayTheyComeLater() {
        let model = MultitrackEditorModel()
        let view = editor(model)
        for action in EditorExportAction.allCases {
            model.lastAction = nil
            view.padPerform(action)
            #expect(model.lastAction == "Mix & Finish comes to iPad in a later build.")
        }
    }
    #endif
}
