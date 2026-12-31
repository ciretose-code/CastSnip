//
//  MultitrackEditorView+Pad.swift
//  CastSnip (iPad)
//
//  The multitrack editor's export actions on iPad.
//

#if os(iOS)
import AutoEditKit
import SwiftUI

extension MultitrackEditorView {
    func padPerform(_ action: EditorExportAction, root: URL = MixCache.directory,
                    defaults: UserDefaults = .standard,
                    ask: (@MainActor (DialogRequest) -> Void)? = nil,
                    notice: @escaping @MainActor (String, String) -> Void = { PlatformDialog.inform($0, message: $1) },
                    share: @escaping @MainActor ([URL]) -> Void = { PlatformWorkspace.share($0) }) {
        switch action {
        case .exportTracks:
            guard !model.isBusy else { return }
            // The system clears temporary export folders.
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("CastSnipExport-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                PlatformDialog.inform("Couldn’t export tracks", message: error.localizedDescription)
                return
            }
            model.export(.twoTracks(directory: directory)) { report in
                share(report.files.map { URL(fileURLWithPath: $0) })
            }
        case .mixAndOpen:
            mixWithChapterCheck(ask: ask) {
                padMixAndOpen(root: root, defaults: defaults, notice: notice)
            }
        }
    }

    private func padMixAndOpen(root: URL, defaults: UserDefaults,
                               notice: @escaping @MainActor (String, String) -> Void) {
        guard !model.isBusy, let review = model.reviewFileName else { return }
        let previous = HiddenMix.latest(forReview: review, in: root).flatMap {
            try? ChapterSidecar.read(ChapterSidecar.url(forMix: $0))
        }
        do {
            let name = ShowDefaultsStore.shared.mixName(forTracks: model.trackURLs)
            let url = try HiddenMix.newURL(named: name, review: review, in: root)
            model.export(.mix(url: url)) { _ in
                guard HiddenMix.isComplete(url, review: review, in: root) else {
                    notice("Couldn’t open mix", "The audio or chapter file is missing or incomplete. Try mixing again.")
                    return
                }
                MixOrigin.record(file: url, review: review, defaults: defaults)
                openInEditor(url, previous)
            }
        } catch {
            notice("Couldn’t create mix", error.localizedDescription)
        }
    }
}
#endif
