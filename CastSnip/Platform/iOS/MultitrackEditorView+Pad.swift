//
//  MultitrackEditorView+Pad.swift
//  CastSnip (iPad)
//
//  The multitrack editor's export actions on iPad.
//

#if os(iOS)
import SwiftUI

extension MultitrackEditorView {
    /// Mix & Finish and Export Edited Tracks. Until they work on iPad, the footer says so.
    func padPerform(_ action: EditorExportAction) {
        model.note("Mix & Finish comes to iPad in a later build.")
    }
}
#endif
