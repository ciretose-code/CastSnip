//
//  AppearanceSettingsView.swift
//  CastSnip
//
//  Settings → Appearance: System, Light or Dark.
//

import SwiftUI

struct AppearanceSettingsView: View {
    @AppStorage(AppearanceMode.defaultsKey) private var raw = AppearanceMode.system.rawValue

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: Binding(
                    get: { AppearanceMode.resolved(raw) },
                    set: { mode in
                        raw = mode.rawValue
                        mode.apply()
                    }
                )) {
                    ForEach(AppearanceMode.allCases) { Text($0.menuTitle).tag($0) }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Appearance")
            } footer: {
                Text("System follows macOS. Light and Dark override it for CastSnip only.")
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 360, idealWidth: 420)
        .padding()
    }
}
