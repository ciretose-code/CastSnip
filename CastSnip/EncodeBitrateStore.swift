//
//  EncodeBitrateStore.swift
//  CastSnip
//
//  Encode to MP3 format: CBR bitrate, channels and sample rate, persisted across launches.
//  A show's episodes use the show's format (Settings → Show; Mostly Security is 96 kbps mono
//  44.1 kHz, like its published episodes).
//

import AppKit
import Foundation
import Observation

enum EncodeBitrate: Int, CaseIterable, Equatable, Identifiable, Sendable {
    case kbps64 = 64
    case kbps96 = 96
    case kbps128 = 128
    case kbps192 = 192

    /// Forecast-class default; used when preference is missing or invalid.
    static let podcastDefault = kbps192

    var id: Int { rawValue }

    var menuTitle: String { "\(rawValue) kbps" }

    static func resolved(_ raw: Int) -> EncodeBitrate {
        EncodeBitrate(rawValue: raw) ?? .podcastDefault
    }
}

enum EncodeChannels: String, CaseIterable, Equatable, Identifiable, Sendable {
    case mono
    case stereo

    var id: String { rawValue }
    var menuTitle: String { self == .mono ? "Mono" : "Stereo" }
    var count: Int { self == .mono ? 1 : 2 }

    static func resolved(_ raw: String?) -> EncodeChannels? { raw.flatMap(EncodeChannels.init(rawValue:)) }
}

/// Output sample rate. `source` keeps the input rate.
enum EncodeSampleRate: Int, CaseIterable, Equatable, Identifiable, Sendable {
    case source = 0
    case hz44100 = 44100
    case hz48000 = 48000

    var id: Int { rawValue }
    var menuTitle: String {
        switch self {
        case .source: return "Same as source"
        case .hz44100: return "44.1 kHz"
        case .hz48000: return "48 kHz"
        }
    }
    /// The rate to ask LAME for (nil = the input rate).
    var hertz: Int? { self == .source ? nil : rawValue }

    static func resolved(_ raw: Int) -> EncodeSampleRate { EncodeSampleRate(rawValue: raw) ?? .source }
}

/// Everything Encode to MP3 needs to know about the output format.
struct EncodeFormat: Equatable, Sendable {
    var bitrate: EncodeBitrate
    var channels: EncodeChannels
    var sampleRate: EncodeSampleRate

    /// The published Mostly Security format (453–466 finals): 96 kbps CBR, mono, 44.1 kHz.
    static let showDefault = EncodeFormat(bitrate: .kbps96, channels: .mono, sampleRate: .hz44100)
}

@Observable
final class EncodeBitrateStore {
    static let shared = EncodeBitrateStore()
    static let defaultsKey = "encodeBitrateKbps"
    static let channelsKey = "encodeChannels"
    static let sampleRateKey = "encodeSampleRate"

    private let defaults: UserDefaults
    var bitrate: EncodeBitrate {
        didSet { defaults.set(bitrate.rawValue, forKey: Self.defaultsKey) }
    }
    /// Last chosen channels; nil until chosen once (then a mono source encodes mono).
    var channels: EncodeChannels? {
        didSet { defaults.set(channels?.rawValue, forKey: Self.channelsKey) }
    }
    var sampleRate: EncodeSampleRate {
        didSet { defaults.set(sampleRate.rawValue, forKey: Self.sampleRateKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Self.defaultsKey) == nil {
            bitrate = .podcastDefault
        } else {
            bitrate = EncodeBitrate.resolved(defaults.integer(forKey: Self.defaultsKey))
        }
        channels = EncodeChannels.resolved(defaults.string(forKey: Self.channelsKey))
        sampleRate = EncodeSampleRate.resolved(defaults.integer(forKey: Self.sampleRateKey))
    }

    /// The format the Encode panel starts with: the show's format for a show file, else the
    /// last choices (a mono source encodes mono unless stereo was chosen before).
    func initialFormat(sourceChannels: Int, showFormat: EncodeFormat?) -> EncodeFormat {
        if let showFormat { return showFormat }
        let ch = channels ?? (sourceChannels == 1 ? .mono : .stereo)
        return EncodeFormat(bitrate: bitrate, channels: ch, sampleRate: sampleRate)
    }

    struct AccessoryControls {
        let popup: NSPopUpButton
        let channelsPopup: NSPopUpButton
        let sampleRatePopup: NSPopUpButton
        let tagsCheckbox: NSButton

        /// The format selected in the panel.
        var format: EncodeFormat {
            EncodeFormat(bitrate: EncodeBitrate.resolved(popup.selectedTag()),
                         channels: channelsPopup.selectedTag() == 1 ? .mono : .stereo,
                         sampleRate: EncodeSampleRate.resolved(sampleRatePopup.selectedTag()))
        }
    }

    private static func row(_ title: String, _ popup: NSPopUpButton) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.alignment = .right
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.widthAnchor.constraint(equalToConstant: 80).isActive = true
        popup.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = NSStackView(views: [label, popup])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    /// Bitrate, channels and sample-rate popups + ID3 checkbox for the Encode save panel.
    @discardableResult
    func attachAccessory(to panel: NSSavePanel, tagging: ID3TaggingStore,
                         format: EncodeFormat? = nil) -> AccessoryControls {
        let start = format ?? EncodeFormat(bitrate: bitrate, channels: channels ?? .stereo, sampleRate: sampleRate)

        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        for option in EncodeBitrate.allCases {
            popup.addItem(withTitle: option.menuTitle)
            popup.lastItem?.tag = option.rawValue
        }
        popup.selectItem(withTag: start.bitrate.rawValue)
        popup.toolTip = "Constant bitrate for the encoded MP3"

        let channelsPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        for option in EncodeChannels.allCases {
            channelsPopup.addItem(withTitle: option.menuTitle)
            channelsPopup.lastItem?.tag = option.count
        }
        channelsPopup.selectItem(withTag: start.channels.count)
        channelsPopup.toolTip = "Mono uses the whole bitrate for one channel (a two-host mix is mono)"

        let ratePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        for option in EncodeSampleRate.allCases {
            ratePopup.addItem(withTitle: option.menuTitle)
            ratePopup.lastItem?.tag = option.rawValue
        }
        ratePopup.selectItem(withTag: start.sampleRate.rawValue)
        ratePopup.toolTip = "Output sample rate (LAME resamples when it differs from the source)"

        let bitrateRow = NSStackView(views: [Self.row("Bitrate:", popup), Self.row("Channels:", channelsPopup),
                                             Self.row("Sample rate:", ratePopup)])
        bitrateRow.orientation = .vertical
        bitrateRow.alignment = .leading
        bitrateRow.spacing = 6

        let checkbox = tagging.makeCheckbox()
        checkbox.setContentCompressionResistancePriority(.required, for: .horizontal)

        // Vertical layout + explicit width: NSSavePanel otherwise clamps a single
        // horizontal row between the separator lines and squashes the popup.
        let stack = NSStackView(views: [bitrateRow, checkbox])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(greaterThanOrEqualToConstant: 300)
        ])
        panel.accessoryView = stack

        return AccessoryControls(popup: popup, channelsPopup: channelsPopup, sampleRatePopup: ratePopup,
                                 tagsCheckbox: checkbox)
    }

    func apply(from popup: NSPopUpButton) {
        bitrate = EncodeBitrate.resolved(popup.selectedTag())
    }

    /// Remember the panel's choices as the next non-show encode's starting point.
    func apply(_ format: EncodeFormat) {
        bitrate = format.bitrate; channels = format.channels; sampleRate = format.sampleRate
    }
}
