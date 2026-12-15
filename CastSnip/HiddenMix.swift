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

    /// Deletes a saved edit's mix folder and its drafts, returning filesystem and draft cleanup errors.
    @MainActor @discardableResult
    static func remove(forReview review: String, in root: URL = MixCache.directory,
                       drafts: EditDrafts?) -> [any Error] {
        guard review.hasPrefix(namePrefix), !review.contains("/") else { return [] }
        let fm = FileManager.default, target = folder(forReview: review, in: root)
        var failures: [any Error] = []
        do {
            // Read the entry's own type so a symlink cannot redirect cleanup to another review.
            guard try fm.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType == .typeDirectory else { return [] }
            var enumerationError: (any Error)?
            let files = fm.enumerator(at: target, includingPropertiesForKeys: nil) { _, error in
                enumerationError = error
                return false
            }?.compactMap { $0 as? URL }
            if let enumerationError { throw enumerationError }
            guard let files else { throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: target]) }

            // Keep the parent folders in place while resolving the drafts' keys.
            for mix in files where mix.pathExtension.lowercased() == "wav" {
                guard try fm.attributesOfItem(atPath: mix.path)[.type] as? FileAttributeType == .typeRegular else { continue }
                try fm.removeItem(at: mix)
                if let failure = drafts?.importedFileDeleted(at: mix) { failures.append(failure) }
            }
            try fm.removeItem(at: target)
        } catch let error as CocoaError where (error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile)
            && !fm.fileExists(atPath: target.path) {
            return failures
        } catch {
            failures.append(error)
        }
        return failures
    }
}
