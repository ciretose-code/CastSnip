//
//  DeviceFeatures.swift
//  CastSnip
//
//  Which on-device features this Mac or iPad can run (AutoEditKit's Capabilities), checked
//  once and on demand. Views disable a control and show the reason instead of failing when
//  it's used.
//

import SwiftUI
import AutoEditKit

@MainActor
@Observable
final class DeviceFeatures {
    static let shared = DeviceFeatures()

    /// On-device transcription (titles, spoken chapter titles, transcript-based summaries).
    private(set) var speech: FeatureAvailability = .available
    /// The on-device language model (summaries, short article titles).
    private(set) var languageModel: FeatureAvailability = .available
    private var checked = false

    /// Checks once (cheap; never downloads anything).
    func refreshIfNeeded() async {
        guard !checked else { return }
        await refresh()
    }

    func refresh() async {
        checked = true
        speech = await Capabilities.speechTranscription()
        languageModel = Capabilities.languageModel()
    }
}

/// The reason a feature can't run here, under its disabled control.
struct UnavailableNote: View {
    let availability: FeatureAvailability

    var body: some View {
        if let reason = availability.reason {
            Label(reason.description, systemImage: "exclamationmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
