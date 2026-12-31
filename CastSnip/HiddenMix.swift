//
//  HiddenMix.swift
//  CastSnip
//
//  Where a saved edit's mix is kept: `<mix cache>/<review file name without .json>/<run>/<file>`.
//

import AutoEditKit
import AVFoundation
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
        // Resolve symlinks in the two roots so /var and /private/var match even after the mix is gone.
        guard owner.lastPathComponent.hasPrefix(namePrefix),
              owner.deletingLastPathComponent().resolvingSymlinksInPath().path
                == root.standardizedFileURL.resolvingSymlinksInPath().path else { return nil }
        return owner.lastPathComponent + ".json"
    }

    static func fileName(_ name: String) -> String {
        let safe = name.replacingOccurrences(of: "/", with: "-", options: .literal)
            .replacingOccurrences(of: ":", with: "-", options: .literal)
        let base = safe.unicodeScalars.drop(while: { $0 == "." })
        return base.isEmpty ? "mix" : String(base)
    }

    static func newURL(named name: String, review: String, in root: URL = MixCache.directory) throws -> URL {
        guard review.hasPrefix(namePrefix), !review.unicodeScalars.contains("/") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let fm = FileManager.default, owner = folder(forReview: review, in: root)
        try fm.createDirectory(at: owner, withIntermediateDirectories: true)
        guard try entryType(owner) == .typeDirectory else { throw CocoaError(.fileWriteFileExists) }
        let run = owner.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: run, withIntermediateDirectories: false)
        return run.appendingPathComponent(fileName(name)).appendingPathExtension("wav")
    }

    private static func entryType(_ url: URL) throws -> FileAttributeType? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
    }

    /// Builds entry URLs under the caller's directory because a URL listing can expand /var to /private/var.
    private static func children(_ directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).map { directory.appendingPathComponent($0) }
    }

    private static func runs(in owner: URL) throws -> [URL] {
        guard owner.lastPathComponent.hasPrefix(namePrefix), try entryType(owner) == .typeDirectory else { return [] }
        return try children(owner).filter {
            try UUID(uuidString: $0.lastPathComponent) != nil && entryType($0) == .typeDirectory
        }
    }

    private static func regularFiles(in run: URL) throws -> [URL] {
        try children(run).filter { try entryType($0) == .typeRegular }
    }

    private static func completed(in run: URL) throws -> [URL] {
        let files = try regularFiles(in: run)
        return files.filter { file in
            file.pathExtension.lowercased() == "wav" &&
                files.contains(file.deletingPathExtension().appendingPathExtension("chapters.json"))
        }
    }

    /// Validate just the newly rendered pair before handing it to the editor.
    static func isComplete(_ mix: URL, review: String, in root: URL) -> Bool {
        let run = mix.deletingLastPathComponent()
        guard Self.review(forMix: mix, in: root) == review,
              UUID(uuidString: run.lastPathComponent) != nil,
              (try? entryType(run.deletingLastPathComponent())) == .typeDirectory,
              (try? entryType(run)) == .typeDirectory,
              let pairs = try? completed(in: run),
              pairs.contains(where: { $0.lastPathComponent == mix.lastPathComponent }),
              let audio = try? AVAudioFile(forReading: mix), audio.length > 0 else { return false }
        return (try? ChapterSidecar.read(ChapterSidecar.url(forMix: mix))) != nil
    }

    static func latest(forReview review: String, in root: URL = MixCache.directory) -> URL? {
        guard review.hasPrefix(namePrefix), !review.unicodeScalars.contains("/"),
              let runs = try? runs(in: folder(forReview: review, in: root)) else { return nil }
        return runs.compactMap { run -> (date: Date, name: String, mix: URL)? in
            guard let mix = try? completed(in: run).first,
                  let date = try? run.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
            return (date, run.lastPathComponent, mix)
        }.max { ($0.date, $0.name) < ($1.date, $1.name) }?.mix
    }

    /// Every other mix file of the saved edit `review`, with or without its chapter sidecar, from the
    /// folder that holds `mix`. Throws when a run cannot be listed.
    static func others(than mix: URL, review: String) throws -> [URL] {
        let run = mix.deletingLastPathComponent(), owner = run.deletingLastPathComponent()
        guard owner.lastPathComponent == folder(forReview: review).lastPathComponent else { return [] }
        return try runs(in: owner).filter { $0.lastPathComponent != run.lastPathComponent }
            .flatMap { try regularFiles(in: $0) }
            .filter { $0.pathExtension.lowercased() == "wav" }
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
                let identity = try? drafts?.identity(of: mix)
                try fm.removeItem(at: mix)
                if let failure = drafts?.importedFileDeleted(at: mix, identity: identity) { failures.append(failure) }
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
