//
//  RecentFilesStore.swift
//  CastSnip
//

import Foundation
import Observation

@Observable
final class RecentFilesStore {
    static let shared = RecentFilesStore()
    static let defaultsKey = "recentPodcastFiles"
    static let maxCount = 10

    private let defaults: UserDefaults
    private let containerPaths: ContainerPaths
    private(set) var entries: [String]

    init(defaults: UserDefaults = .standard, paths: ContainerPaths = .init()) {
        self.defaults = defaults
        self.containerPaths = paths
        let saved = defaults.stringArray(forKey: Self.defaultsKey) ?? []
        var seen: Set<String> = []
        let entries = paths.home == nil ? saved : saved
            .map { paths.stored($0) }.filter { seen.insert($0).inserted }
        self.entries = entries
        if entries != saved { defaults.set(entries, forKey: Self.defaultsKey) }
    }

    func remember(_ url: URL) {
        guard !SampleEpisode.isSample(url) else { return }

        let path = containerPaths.stored(url.path)
        var seen: Set<String> = [path]
        var next = entries.map { containerPaths.stored($0) }.filter {
            containerPaths.home == nil ? $0 != path : seen.insert($0).inserted
        }
        next.insert(path, at: 0)
        if next.count > Self.maxCount {
            next = Array(next.prefix(Self.maxCount))
        }
        entries = next
        defaults.set(next, forKey: Self.defaultsKey)
    }

    func paths() -> [String] {
        var seen: Set<String> = []
        return entries.map { containerPaths.resolve($0) }.filter {
            containerPaths.home == nil || seen.insert($0).inserted
        }
    }

    func urls() -> [URL] {
        paths().map { URL(fileURLWithPath: $0) }
    }

    func clear() {
        entries = []
        defaults.removeObject(forKey: Self.defaultsKey)
    }

}
