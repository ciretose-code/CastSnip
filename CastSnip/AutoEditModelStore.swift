//
//  AutoEditModelStore.swift
//  CastSnip
//
//  The filler model Auto Edit uses (a `*.autoeditmodel` folder). One ships inside
//  the app (Models/pu-all23.autoeditmodel in the repo) and is used by default.
//  Models are replaceable: installing one copies it into Application Support and
//  uses it instead, until "Use Built-in Model" removes it.
//

import Foundation
import Observation
import AutoEditKit

@Observable
final class AutoEditModelStore {
    static let shared = AutoEditModelStore()
    static let currentKey = "autoEditCurrentModel"

    /// The model that ships in the app bundle.
    static let builtInModelID = "pu-all23"
    static var builtInURL: URL? { Bundle.main.url(forResource: builtInModelID, withExtension: "autoeditmodel") }

    private let defaults: UserDefaults
    private let directory: URL
    private let builtIn: URL?
    /// The model in use: the installed one, else the built-in one.
    private(set) var current: ModelManifest?
    private(set) var currentURL: URL?
    /// Whether the model in use is the built-in one (nothing is installed, or the installed one can't be read).
    private(set) var isBuiltIn = false
    var lastError: String?

    init(defaults: UserDefaults = .standard, directory: URL? = nil, builtIn: URL? = AutoEditModelStore.builtInURL) {
        self.defaults = defaults
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AutoEdit/Models", isDirectory: true)
        self.builtIn = builtIn
        reload()
    }

    private static func manifest(at url: URL) throws -> ModelManifest {
        try JSONDecoder().decode(ModelManifest.self, from: Data(contentsOf: url.appendingPathComponent("manifest.json")))
    }

    /// The installed model's folder for a saved name, or nil when the name is not a plain
    /// `<id>.autoeditmodel` folder name (so it can never point outside `directory`).
    private func installedURL(named name: String) -> URL? {
        guard name.hasSuffix(".autoeditmodel"), !name.contains("/"), !name.hasPrefix(".") else { return nil }
        return directory.appendingPathComponent(name)
    }

    private func reload() {
        current = nil
        currentURL = nil
        isBuiltIn = false
        if let name = defaults.string(forKey: Self.currentKey) {
            do {
                guard let url = installedURL(named: name) else { throw CocoaError(.fileReadInvalidFileName) }
                current = try Self.manifest(at: url)
                currentURL = url
                return
            } catch {
                lastError = "Installed model could not be read: \(error)"
            }
        }
        if let builtIn, let manifest = try? Self.manifest(at: builtIn) {
            current = manifest
            currentURL = builtIn
            isBuiltIn = true
        }
    }

    /// Copies a `.autoeditmodel` folder into Application Support and makes it current.
    func install(from source: URL) throws {
        let manifest = try Self.manifest(at: source)
        let name = "\(manifest.modelID).autoeditmodel"
        guard manifest.format == "autoeditmodel", let target = installedURL(named: name) else {
            throw NSError(domain: "AutoEdit", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not an AutoEdit model bundle."])
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
        try FileManager.default.copyItem(at: source, to: target)
        _ = try FillerModel(bundle: target)  // fails early if Core ML can't load it
        defaults.set(name, forKey: Self.currentKey)
        lastError = nil
        reload()
    }

    /// Removes the installed model, so the built-in one is used again.
    func useBuiltIn() {
        if let name = defaults.string(forKey: Self.currentKey), let url = installedURL(named: name) {
            try? FileManager.default.removeItem(at: url)
        }
        defaults.removeObject(forKey: Self.currentKey)
        lastError = nil
        reload()
    }
}
