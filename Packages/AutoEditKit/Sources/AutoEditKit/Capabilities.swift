import CoreML
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
#if canImport(Speech)
import Speech
#endif

/// Whether a feature can run on this device, and if not, why. Apps check this up front
/// to disable a control and show the reason, rather than failing when it is used.
public enum FeatureAvailability: Sendable, Equatable {
    case available
    case unavailable(UnavailableReason)

    public var isAvailable: Bool { self == .available }

    /// Available now, or missing only a model the feature downloads itself when started
    /// (the speech model for a supported language). Controls that start the feature stay
    /// enabled in that case; the reason is still shown.
    public var canRun: Bool {
        switch self {
        case .available, .unavailable(.assetsNotInstalled): true
        case .unavailable: false
        }
    }

    public var reason: UnavailableReason? {
        if case .unavailable(let r) = self { return r }
        return nil
    }
}

public enum UnavailableReason: Sendable, Equatable, CustomStringConvertible {
    /// Needs a newer OS (macOS 26 / iOS 26).
    case osTooOld
    /// This device can't run Apple Intelligence / on-device speech.
    case deviceNotEligible
    /// Apple Intelligence is turned off in Settings.
    case appleIntelligenceNotEnabled
    /// The on-device language model is still downloading or preparing.
    case modelNotReady
    /// On-device speech transcription isn't available on this device.
    case speechUnavailable
    /// The language isn't supported by on-device speech transcription.
    case unsupportedLocale(String)
    /// The speech model for this language isn't downloaded yet; transcribing downloads it.
    case assetsNotInstalled(String)
    /// No filler model was found at the configured location.
    case modelMissing(String)
    /// A filler model was found but can't be used (wrong format or damaged).
    case modelInvalid(String)
    /// Anything the frameworks report that isn't listed above.
    case other(String)

    public var description: String {
        switch self {
        case .osTooOld: "Needs macOS 26 or iPadOS 26."
        case .deviceNotEligible: "This device doesn't support Apple Intelligence."
        case .appleIntelligenceNotEnabled: "Apple Intelligence is turned off. Turn it on in Settings."
        case .modelNotReady: "The on-device model is still downloading. Try again later."
        case .speechUnavailable: "On-device speech transcription isn't available on this device."
        case .unsupportedLocale(let l): "On-device transcription doesn't support \(l)."
        case .assetsNotInstalled(let l): "The speech model for \(l) downloads from Apple the first time you transcribe."
        case .modelMissing(let p): "No filler model found at \(p)."
        case .modelInvalid(let why): "The filler model can't be used: \(why)."
        case .other(let s): s
        }
    }
}

/// One check per device-dependent feature.
public enum Capabilities {
    /// On-device speech transcription (SpeechTranscriber) for `locale`: OS, device support,
    /// language support and whether the language's model is installed. Never downloads.
    public static func speechTranscription(locale: Locale = Locale(identifier: "en-US")) async -> FeatureAvailability {
        #if canImport(Speech)
        guard #available(macOS 26.0, iOS 26.0, *) else { return .unavailable(.osTooOld) }
        guard SpeechTranscriber.isAvailable else { return .unavailable(.speechUnavailable) }
        guard let l = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            return .unavailable(.unsupportedLocale(locale.identifier))
        }
        let installed = await SpeechTranscriber.installedLocales
        guard installed.contains(where: { $0.identifier(.bcp47) == l.identifier(.bcp47) }) else {
            return .unavailable(.assetsNotInstalled(l.identifier))
        }
        return .available
        #else
        return .unavailable(.speechUnavailable)
        #endif
    }

    /// The on-device language model (FoundationModels): titles, article titles, summaries.
    public static func languageModel() -> FeatureAvailability {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, iOS 26.0, *) else { return .unavailable(.osTooOld) }
        return languageModel(SystemLanguageModel.default.availability)
        #else
        return .unavailable(.osTooOld)
        #endif
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, iOS 26.0, *)
    static func languageModel(_ a: SystemLanguageModel.Availability) -> FeatureAvailability {
        switch a {
        case .available: return .available
        case .unavailable(.deviceNotEligible): return .unavailable(.deviceNotEligible)
        case .unavailable(.appleIntelligenceNotEnabled): return .unavailable(.appleIntelligenceNotEnabled)
        case .unavailable(.modelNotReady): return .unavailable(.modelNotReady)
        case .unavailable(let other): return .unavailable(.other("On-device model unavailable (\(other))."))
        }
    }
    #endif

    /// The filler detector bundle (`<id>.autoeditmodel/`) at `url`: present, a supported
    /// manifest, and a compiled Core ML model. `load` also loads it (slower, catches a
    /// damaged model); off by default.
    public static func fillerModel(at url: URL?, load: Bool = false) -> FeatureAvailability {
        guard let url else { return .unavailable(.modelMissing("(no location set)")) }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return .unavailable(.modelMissing(url.path))
        }
        let manifest: ModelManifest
        do {
            manifest = try JSONDecoder().decode(ModelManifest.self, from: Data(contentsOf: url.appendingPathComponent("manifest.json")))
        } catch {
            return .unavailable(.modelInvalid("manifest.json is missing or unreadable"))
        }
        guard manifest.format == "autoeditmodel", manifest.formatVersion == 1 else {
            return .unavailable(.modelInvalid("unsupported bundle \(manifest.format) v\(manifest.formatVersion)"))
        }
        guard fm.fileExists(atPath: url.appendingPathComponent("Detector.mlmodelc").path) else {
            return .unavailable(.modelInvalid("Detector.mlmodelc is missing"))
        }
        if load {
            do { _ = try FillerModel(bundle: url) } catch { return .unavailable(.modelInvalid("\(error)")) }
        }
        return .available
    }
}
