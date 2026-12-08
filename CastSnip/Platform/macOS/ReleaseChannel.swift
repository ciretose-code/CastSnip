//
//  ReleaseChannel.swift
//  CastSnip
//
//  Which release avenue this binary is. Debug, Release, and the GitHub
//  (osxr) archive are OPEN_SOURCE. The AppStore configuration, which the
//  CastSnip scheme archives for Xcode Cloud TestFlight, is APP_STORE.
//

import Foundation

#if APP_STORE && OPEN_SOURCE
#error("APP_STORE and OPEN_SOURCE cannot both be set")
#elseif APP_STORE
#elseif OPEN_SOURCE
#else
#error("Set SWIFT_ACTIVE_COMPILATION_CONDITIONS to APP_STORE or OPEN_SOURCE")
#endif

enum ReleaseChannel: Equatable {
    case appStore
    case openSource

    static var current: ReleaseChannel {
        #if APP_STORE
        .appStore
        #elseif OPEN_SOURCE
        .openSource
        #endif
    }

    /// GitHub release checks ship only in the open-source binary.
    /// The App Store build must not offer an off-store download.
    var offersGitHubUpdates: Bool {
        self == .openSource
    }
}
