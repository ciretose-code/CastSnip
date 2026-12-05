//
//  ID3MetadataMapping.swift
//  CastSnip
//

import Foundation

enum ID3MetadataMapping {
    static func applyString(key: String, value: String, to podcast: Podcast) {
        switch key {
        case "TALB":
            podcast.title = value
        case "TIT2":
            podcast.episode = value
        case "TPE1":
            podcast.artist = value
        case "TYER":
            podcast.year = value.trimmingCharacters(in: .whitespacesAndNewlines)
        case "TDRC":
            // ID3v2.4 recording time — keep the leading year digits.
            let digits = value.prefix(while: { $0.isNumber })
            if digits.count >= 4 {
                podcast.year = String(digits.prefix(4))
            }
        case "COMM":
            podcast.summary = value
        case "USLT":
            if podcast.summary.isEmpty {
                podcast.summary = value
            }
        case "TLEN":
            if let tlen = UInt32(value), tlen > 0, (podcast.durationInMillis ?? 0) == 0 {
                podcast.durationInMillis = tlen
            }
        default:
            break
        }
    }

    /// Frames that also carry the show name, in the order they fill an empty Show.
    /// `applyString` ignores them. The load path collects them and calls
    /// `applyShowTitleFallback` once the whole tag has been read.
    static let showTitleFallbackKeys = ["TPE2", "TIT1"]

    /// Fills an empty Show from the first non-empty fallback frame, TPE2 then TIT1.
    static func applyShowTitleFallback(_ values: [String: String], to podcast: Podcast) {
        guard podcast.title.isEmpty else { return }
        for key in showTitleFallbackKeys {
            if let value = values[key], !value.isEmpty {
                podcast.title = value
                return
            }
        }
    }
}
