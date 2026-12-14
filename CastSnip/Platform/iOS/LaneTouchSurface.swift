//
//  LaneTouchSurface.swift
//  CastSnip (iPad)
//
//  Touch handling over the multitrack editor's track lanes. Passes touches through for now.
//

#if os(iOS)
import SwiftUI

struct LaneTouchLayer: View {
    let model: MultitrackEditorModel
    let width: CGFloat
    let rulerHeight: CGFloat
    let laneHeight: CGFloat

    var body: some View {
        Color.clear
    }
}
#endif
