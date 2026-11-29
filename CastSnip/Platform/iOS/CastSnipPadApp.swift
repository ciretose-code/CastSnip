//
//  CastSnipPadApp.swift
//  CastSnip (iPad)
//
//  Placeholder entry point while the shared sources move onto the platform layer
//  (Phase 2.1). The shared CastSnipApp becomes the iPad's entry point in Phase 2.4.
//

import SwiftUI

@main
struct CastSnipPadApp: App {
    var body: some Scene {
        WindowGroup {
            ContentUnavailableView("CastSnip for iPad",
                                   systemImage: "waveform",
                                   description: Text("This build only checks the iPad project. The editor arrives in a later build."))
        }
    }
}
