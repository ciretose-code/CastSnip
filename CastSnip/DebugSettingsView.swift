//
//  DebugSettingsView.swift
//  CastSnip
//
//  Settings → Debug: one checkbox that adds a Debug menu to the menu bar (off by default).
//  The menu holds shortcuts to the files the app keeps for itself, for diagnosing problems.
//

#if os(macOS)
import AppKit
import SwiftUI

enum DebugSettings {
    /// UserDefaults key behind the checkbox; the Debug menu shows only while it is true.
    static let showsMenuKey = "showsDebugMenu"

    /// Application Support/AutoEdit: reviews, transcripts, mixes and models.
    static var autoEditFolder: URL { MultitrackEditorModel.reviewsDirectory.deletingLastPathComponent() }

    static func showAutoEditFolder() {
        try? FileManager.default.createDirectory(at: autoEditFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(autoEditFolder)
    }
}

struct DebugSettingsView: View {
    @AppStorage(DebugSettings.showsMenuKey) private var showsMenu = false

    var body: some View {
        Form {
            Section {
                Toggle("Show Debug menu", isOn: $showsMenu)
                Text("Adds a Debug menu to the menu bar with shortcuts to the review labels and the folder where CastSnip keeps its working files.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
#endif
