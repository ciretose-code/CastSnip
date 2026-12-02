//
//  BuiltInFillerModelTests.swift
//  CastSnipTests
//
//  The filler model that ships in the app (Models/pu-all23.autoeditmodel) is the default;
//  a model installed from Settings → Auto Edit replaces it until it is removed.
//

import Foundation
import Testing
import AutoEditKit
@testable import CastSnip

struct BuiltInFillerModelTests {
    private func freshDefaults() -> UserDefaults {
        let name = "BuiltInFillerModelTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("BuiltInFillerModelTests-\(UUID().uuidString)", isDirectory: true)
    }

    /// A copy of the built-in bundle under another model ID, as a model the user installs.
    private func otherModel(id: String, in dir: URL) throws -> URL {
        let builtIn = try #require(AutoEditModelStore.builtInURL)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let copy = dir.appendingPathComponent("source-\(id).autoeditmodel")
        try FileManager.default.copyItem(at: builtIn, to: copy)
        let manifestURL = copy.appendingPathComponent("manifest.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        json["modelID"] = id
        try JSONSerialization.data(withJSONObject: json).write(to: manifestURL)
        return copy
    }

    @Test func theAppShipsAModelThatCoreMLLoads() throws {
        let url = try #require(AutoEditModelStore.builtInURL, "the model folder is missing from the app bundle")
        let model = try FillerModel(bundle: url)
        #expect(model.manifest.modelID == AutoEditModelStore.builtInModelID)
        #expect(model.manifest.classes == ["silence", "speech", "filler", "reaction"])
    }

    @Test func theBuiltInModelScoresAudio() throws {
        let model = try FillerModel(bundle: try #require(AutoEditModelStore.builtInURL))
        let quiet = FillerFeatures.compute(MonoAudio(samples: [Float](repeating: 0, count: 32_000), sampleRate: 16_000))
        let p = try model.probabilities(track: 0, features: [quiet, quiet])
        #expect(p.count == 4)
        #expect(p.allSatisfy { $0.count == quiet.frames } && quiet.frames > 100)
        for t in stride(from: 0, to: quiet.frames, by: 25) {
            let sum = p.reduce(Float(0)) { $0 + $1[t] }
            #expect(abs(sum - 1) < 1e-3, "frame \(t): the class probabilities sum to \(sum)")
        }
    }

    @Test func withNothingInstalledTheBuiltInModelIsUsed() throws {
        let models = AutoEditModelStore(defaults: freshDefaults(), directory: tempDir())
        #expect(models.current?.modelID == AutoEditModelStore.builtInModelID)
        #expect(models.currentURL == AutoEditModelStore.builtInURL)
        #expect(models.isBuiltIn)
        #expect(models.lastError == nil)
    }

    @Test func anInstalledModelReplacesTheBuiltInUntilRemoved() throws {
        let defaults = freshDefaults(), dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let models = AutoEditModelStore(defaults: defaults, directory: dir.appendingPathComponent("Models"))
        try models.install(from: otherModel(id: "other-model", in: dir))
        #expect(models.current?.modelID == "other-model")
        #expect(!models.isBuiltIn)
        let installed = try #require(models.currentURL)
        #expect(installed.path.hasPrefix(dir.path))

        // still the installed one after a relaunch
        let relaunched = AutoEditModelStore(defaults: defaults, directory: dir.appendingPathComponent("Models"))
        #expect(relaunched.current?.modelID == "other-model" && !relaunched.isBuiltIn)

        relaunched.useBuiltIn()
        #expect(relaunched.current?.modelID == AutoEditModelStore.builtInModelID && relaunched.isBuiltIn)
        #expect(!FileManager.default.fileExists(atPath: installed.path), "the installed copy is removed")
        #expect(defaults.string(forKey: AutoEditModelStore.currentKey) == nil)
        let again = AutoEditModelStore(defaults: defaults, directory: dir.appendingPathComponent("Models"))
        #expect(again.isBuiltIn)
    }

    @Test func anUnreadableInstalledModelFallsBackToTheBuiltIn() {
        let defaults = freshDefaults()
        defaults.set("gone.autoeditmodel", forKey: AutoEditModelStore.currentKey)
        let models = AutoEditModelStore(defaults: defaults, directory: tempDir())
        #expect(models.current?.modelID == AutoEditModelStore.builtInModelID && models.isBuiltIn)
        #expect(models.lastError != nil, "the user is told the installed model was not used")
    }

    @Test func aModelNameCannotPointOutsideTheModelsFolder() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outside = dir.appendingPathComponent("outside.autoeditmodel")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let models = AutoEditModelStore(defaults: freshDefaults(), directory: dir.appendingPathComponent("Models"))
        // a bundle whose model ID walks up a folder is refused
        #expect(throws: (any Error).self) { try models.install(from: otherModel(id: "../outside", in: dir)) }
        #expect(models.isBuiltIn)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: outside.path)) == [], "the folder outside is untouched")
        // a saved name that walks up a folder is neither read nor removed
        let defaults = freshDefaults()
        defaults.set("../outside.autoeditmodel", forKey: AutoEditModelStore.currentKey)
        let tampered = AutoEditModelStore(defaults: defaults, directory: dir.appendingPathComponent("Models"))
        #expect(tampered.isBuiltIn && tampered.lastError != nil)
        tampered.useBuiltIn()
        #expect(FileManager.default.fileExists(atPath: outside.path))
    }

    @Test func withoutABuiltInModelNothingIsCurrent() {
        let models = AutoEditModelStore(defaults: freshDefaults(), directory: tempDir(), builtIn: nil)
        #expect(models.current == nil && models.currentURL == nil && !models.isBuiltIn)
    }
}
