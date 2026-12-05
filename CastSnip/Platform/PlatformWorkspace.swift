//
//  PlatformWorkspace.swift
//  CastSnip
//
//  Opening links and handing files to the user: the browser on both platforms; Finder on the
//  Mac, the share sheet on iPad.
//

import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
enum PlatformWorkspace {
    /// Opens a web link (or any URL) in the default app.
    static func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    /// Shows the files to the user: selected in Finder on the Mac, in the share sheet on iPad
    /// (Save to Files, AirDrop, Mail, Google Drive …).
    static func revealOrShare(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting(urls)
        #else
        share(urls)
        #endif
    }

    #if os(iOS)
    /// The share sheet for `items`, from the front window (a popover from its center on iPad).
    static func share(_ items: [Any]) {
        guard let presenter = frontViewController() else { return }
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = presenter.view
            pop.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        presenter.present(sheet, animated: true)
    }

    /// The top-most presented view controller of the foreground window.
    static func frontViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var top = (scene?.keyWindow ?? scene?.windows.first)?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
    #endif
}
