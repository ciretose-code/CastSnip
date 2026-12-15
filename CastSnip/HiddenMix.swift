//
//  HiddenMix.swift
//  CastSnip
//
//  Where a saved edit's mix is kept: `<mix cache>/<review file name without .json>/<run>/<file>`.
//

import Foundation

enum HiddenMix {
    static let namePrefix = "review-"   // how `ReviewLog.fileName(for:)` starts every review file name

    /// The folder for the mixes of the saved edit whose review file is named `review`.
    static func folder(forReview review: String, in root: URL = MixCache.directory) -> URL {
        root.appendingPathComponent(review.hasSuffix(".json") ? String(review.dropLast(5)) : review, isDirectory: true)
    }

    /// The review file name for a mix at `<root>/review-…/<run>/<file>`, else nil.
    static func review(forMix mix: URL, in root: URL = MixCache.directory) -> String? {
        let owner = mix.standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent()
        // Its parent is standardized as a folder, as `root` is, so a mix that is gone still matches.
        guard owner.lastPathComponent.hasPrefix(namePrefix),
              owner.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path else { return nil }
        return owner.lastPathComponent + ".json"
    }

    /// Deletes the saved edit's mix folder and the drafts of the mixes in it, and returns the drafts
    /// that could not be deleted. Does nothing unless `review` is a plain `review-` file name.
    @MainActor @discardableResult
    static func remove(forReview review: String, in root: URL = MixCache.directory,
                       drafts: EditDrafts?) -> [EditDrafts.ResolutionError] {
        guard review.hasPrefix(namePrefix), !review.contains("/") else { return [] }
        let fm = FileManager.default, target = folder(forReview: review, in: root)
        let files = fm.enumerator(at: target, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        var failures: [EditDrafts.ResolutionError] = []
        // A mix is deleted while its folder is still there, so its draft's key resolves as it did when written.
        for mix in files where mix.pathExtension.lowercased() == "wav" {
            guard (try? fm.removeItem(at: mix)) != nil else { continue }
            if let failure = drafts?.importedFileDeleted(at: mix) { failures.append(failure) }
        }
        try? fm.removeItem(at: target)
        return failures
    }
}
