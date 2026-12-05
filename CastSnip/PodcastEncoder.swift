//
//  PodcastEncoder.swift
//  CastSnip
//
//  Encode PCM (WAV/AIFF and other AVAudioFile-readable sources) to a podcast file.
//
//  Encode settings via in-process LAME:
//  - MP3: CBR at a chosen bitrate (64 / 96 / 128 / 192 kbps), mono or stereo,
//    at the source rate or a chosen one (LAME resamples).
//  - Fallback: AAC .m4a via AVAssetExportSession (AppleM4A) if LameEncoder
//    throws and ID3 tags are off (the .m4a gets no tags). Chosen because Core
//    Audio cannot emit MP3 on current macOS.
//

import AVFoundation
import Foundation
import OSLog

enum PodcastEncoder {
    private static let logger = Logger(subsystem: "com.castsnip", category: "PodcastEncoder")

    enum Tool: Equatable {
        case lameInProcess
        case aacM4A
    }

    enum EncodeError: LocalizedError {
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .failed(let message):
                return message
            }
        }
    }

    /// In-process LAME is always preferred once the package product is linked.
    static func preferredTool() -> Tool {
        .lameInProcess
    }

    /// Encodes `input` toward `output`. AAC fallback rewrites the extension to `m4a`.
    /// When `using` is nil and `includeTags` is false, LAME failures fall back to AAC so the
    /// app still produces a file. The AAC file carries no ID3 tags, so with `includeTags` true
    /// the LAME error is thrown instead of writing an untagged file.
    /// After a successful MP3 encode, `tagging` is written as ID3v2.3 (show, chapters, art).
    @discardableResult
    static func encode(
        from input: URL,
        to output: URL,
        using tool: Tool? = nil,
        tagging podcast: Podcast? = nil,
        includeTags: Bool = true,
        preparedTag: Data? = nil,
        bitrateKbps: Int = 192,
        channels: EncodeChannels = .stereo,
        sampleRate: EncodeSampleRate = .source,
        encoder: ((URL, URL, ((Double) -> Void)?) throws -> Void)? = nil,
        progress: ((Double) -> Void)? = nil
    ) async throws -> URL {
        let resolved = tool ?? preferredTool()
        switch resolved {
        case .lameInProcess:
            do {
                if let encoder {
                    try encoder(input, output, progress)
                } else {
                    try LameEncoder.encode(
                        from: input,
                        to: output,
                        bitrateKbps: bitrateKbps,
                        channels: channels,
                        outputSampleRate: sampleRate.hertz,
                        progress: progress
                    )
                }
                if includeTags {
                    if let preparedTag {
                        try ID3Writer.write(from: output, to: output, tag: preparedTag)
                    } else if let podcast {
                        try ID3Writer.write(podcast: podcast, from: output, to: output)
                    }
                }
                return output
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if tool != nil { throw error }
                if includeTags {
                    throw error
                }
                logger.error("LAME encode failed (\(error.localizedDescription)); falling back to AAC .m4a")
                return try await encodeAAC(from: input, replacing: output, progress: progress)
            }
        case .aacM4A:
            return try await encodeAAC(from: input, replacing: output, progress: progress)
        }
    }

    private static func encodeAAC(
        from input: URL,
        replacing output: URL,
        progress: ((Double) -> Void)?
    ) async throws -> URL {
        let dest = output.deletingPathExtension().appendingPathExtension("m4a")
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }

        let asset = AVURLAsset(url: input)
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw EncodeError.failed("AAC export is not available")
        }

        progress?(0)
        do {
            try await session.export(to: dest, as: .m4a)
        } catch is CancellationError {
            throw EncodeError.failed("AAC export cancelled")
        } catch {
            throw EncodeError.failed(error.localizedDescription)
        }
        progress?(1)
        return dest
    }
}
