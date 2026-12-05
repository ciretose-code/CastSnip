//
//  EncodeBitrateStore.swift
//  CastSnip
//
//  Encode to MP3 format: CBR bitrate, channels and sample rate, persisted across launches.
//  A show's episodes use the show's format (Settings → Show; Mostly Security is 96 kbps mono
//  44.1 kHz, like its published episodes).
//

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

    /// Remember the panel's choices as the next non-show encode's starting point.
    func apply(_ format: EncodeFormat) {
        bitrate = format.bitrate; channels = format.channels; sampleRate = format.sampleRate
    }
}
