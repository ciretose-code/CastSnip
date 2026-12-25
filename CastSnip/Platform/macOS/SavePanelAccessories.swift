//
//  SavePanelAccessories.swift
//  CastSnip (Mac)
//
//  The Encode and Save panels' accessory views (bitrate, channels, sample rate, ID3 tags).
//  iPad shows the same choices in SwiftUI (EncodeOptionsSheet).
//

import AppKit
import Foundation

extension EncodeBitrateStore {
    struct AccessoryControls {
        let popup: NSPopUpButton
        let channelsPopup: NSPopUpButton
        let sampleRatePopup: NSPopUpButton
        let loudnessCheckbox: NSButton
        let loudnessTarget: EncodeLoudness
        let tagsCheckbox: NSButton

        /// The format selected in the panel.
        var format: EncodeFormat {
            EncodeFormat(bitrate: EncodeBitrate.resolved(popup.selectedTag()),
                         channels: channelsPopup.selectedTag() == 1 ? .mono : .stereo,
                         sampleRate: EncodeSampleRate.resolved(sampleRatePopup.selectedTag()),
                         loudness: loudnessCheckbox.state == .on ? loudnessTarget : nil)
        }
    }

    fileprivate static func row(_ title: String, _ popup: NSPopUpButton) -> NSStackView {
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
        let start = format ?? initialFormat(sourceChannels: 2, showFormat: nil)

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

        let loudnessCheckbox = NSButton(checkboxWithTitle: loudnessTarget.checkboxTitle, target: nil, action: nil)
        loudnessCheckbox.state = start.loudness == nil ? .off : .on
        loudnessCheckbox.toolTip = EncodeLoudness.checkboxHelp

        let checkbox = tagging.makeCheckbox()
        checkbox.setContentCompressionResistancePriority(.required, for: .horizontal)

        // Vertical layout + explicit width: NSSavePanel otherwise clamps a single
        // horizontal row between the separator lines and squashes the popup.
        let stack = NSStackView(views: [bitrateRow, loudnessCheckbox, checkbox])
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
                                 loudnessCheckbox: loudnessCheckbox, loudnessTarget: loudnessTarget,
                                 tagsCheckbox: checkbox)
    }

    func apply(from popup: NSPopUpButton) {
        bitrate = EncodeBitrate.resolved(popup.selectedTag())
    }
}

extension ID3TaggingStore {
    func makeCheckbox() -> NSButton {
        let checkbox = NSButton(checkboxWithTitle: Self.checkboxTitle, target: nil, action: nil)
        checkbox.state = includeTags ? .on : .off
        checkbox.toolTip = Self.checkboxHelp
        return checkbox
    }

    @discardableResult
    func attachCheckbox(to panel: NSSavePanel) -> NSButton {
        let checkbox = makeCheckbox()
        panel.accessoryView = checkbox
        return checkbox
    }

    func apply(from checkbox: NSButton) {
        includeTags = checkbox.state == .on
    }
}
