//
//  MacEpisodeRouting.swift
//  CastSnip
//
//  Where a Mac open request lands. The iPad app is not involved: it always edits one episode.
//

import Foundation

/// Which window should take an Open.
enum MacEpisodeOpen: Equatable {
    /// The file is already open in another window. Bring that window forward.
    case focusExisting
    /// Open in the window that received the command, replacing what it shows.
    case replaceCurrent
    /// The current window is already editing something else. Open a new window.
    case newWindow
}

enum MacEpisodeRouting {
    static func path(of url: URL) -> String {
        url.standardizedFileURL.path
    }

    /// `currentPath` is the file the command's window is showing, if any.
    /// `currentIsOccupied` is that window already editing (a file, unsaved work, or a multitrack edit).
    /// `openPaths` are the files shown by every window, including the current one.
    static func decide(
        opening path: String,
        currentPath: String?,
        currentIsOccupied: Bool,
        openPaths: [String]
    ) -> MacEpisodeOpen {
        if openPaths.contains(path), currentPath != path {
            return .focusExisting
        }
        if currentPath == path || !currentIsOccupied {
            return .replaceCurrent
        }
        return .newWindow
    }
}
