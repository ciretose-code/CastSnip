import Foundation
import SwiftUI
import Testing
@testable import CastSnip

/// The multitrack editor's export actions on iPad.
@MainActor
struct PadMultitrackExportTests {
    #if os(iOS)
    private func editor(_ model: MultitrackEditorModel) -> MultitrackEditorView {
        MultitrackEditorView(model: model, windowWidth: 1180, openInEditor: { _, _ in }, close: {})
    }

    @Test func exportActionsSayTheyComeLater() {
        let model = MultitrackEditorModel()
        let view = editor(model)
        for action in EditorExportAction.allCases {
            model.lastAction = nil
            view.padPerform(action)
            #expect(model.lastAction == "Mix & Finish comes to iPad in a later build.")
        }
    }

    @Test func exportActionsShowANotice() {
        let center = DialogCenter.shared
        // Notices other tests left in the shared center are dismissed first (Cancel, or OK for a notice).
        while let waiting = center.current { center.dismiss(waiting.id) }
        editor(MultitrackEditorModel()).padPerform(.mixAndOpen)
        #expect(center.current?.title == "Mix & Finish comes to iPad in a later build")
        while let waiting = center.current { center.dismiss(waiting.id) }
    }
    #endif
}
