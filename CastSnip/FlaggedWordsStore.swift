//
//  FlaggedWordsStore.swift
//  CastSnip
//
//  The private Flagged Words list (Settings → Auto Edit). Saved only in this Mac's app
//  container, Application Support/AutoEdit/FlaggedWords.json (AutoEditKit
//  `FlaggedWordList`); never in a review file, label, export or repo.
//

import Foundation
import Observation
import AutoEditKit

@Observable
final class FlaggedWordsStore {
    static let shared = FlaggedWordsStore()

    let url: URL
    private let defaults: UserDefaults
    static let swearKey = "flagCommonSwearWords"
    /// Also flag the built-in common swear words (AutoEditKit; not private). Off by default.
    var flagsSwearWords: Bool {
        didSet { defaults.set(flagsSwearWords, forKey: Self.swearKey) }
    }
    /// Saved on every change.
    var terms: [FlaggedTerm] {
        didSet { save() }
    }
    var lastError: String?

    init(url: URL = FlaggedWordList.defaultURL, defaults: UserDefaults = .standard) {
        self.url = url
        self.defaults = defaults
        flagsSwearWords = defaults.bool(forKey: Self.swearKey)
        terms = FlaggedWordList.load(from: url).terms
    }

    /// Something to look for: your words, or the built-in swear words.
    var hasAnything: Bool { flagsSwearWords || !activeTerms.isEmpty }

    /// Terms with at least one usable word (what the editor matches).
    var activeTerms: [FlaggedTerm] { FlaggedWordList(terms: terms).activeTerms }

    func add() { terms.append(FlaggedTerm(term: "")) }

    func remove(_ id: UUID) { terms.removeAll { $0.id == id } }

    private func save() {
        do {
            try FlaggedWordList(terms: terms).save(to: url)
            lastError = nil
        } catch {
            lastError = "Could not save the list: \(error.localizedDescription)"
        }
    }
}
