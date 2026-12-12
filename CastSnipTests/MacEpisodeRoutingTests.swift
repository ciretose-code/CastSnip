//
//  MacEpisodeRoutingTests.swift
//  CastSnipTests
//

import Testing
@testable import CastSnip

#if os(macOS)
struct MacEpisodeRoutingTests {
    @Test func anIdleWindowOpensTheFileInPlace() {
        let choice = MacEpisodeRouting.decide(
            opening: "/ep/a.mp3",
            currentPath: nil,
            currentIsOccupied: false,
            openPaths: []
        )
        #expect(choice == .replaceCurrent)
    }

    @Test func aWindowAlreadyEditingOpensADifferentEpisodeInANewWindow() {
        let choice = MacEpisodeRouting.decide(
            opening: "/ep/b.mp3",
            currentPath: "/ep/a.mp3",
            currentIsOccupied: true,
            openPaths: ["/ep/a.mp3"]
        )
        #expect(choice == .newWindow)
    }

    @Test func aFileAlreadyOpenInAnotherWindowIsFocused() {
        let choice = MacEpisodeRouting.decide(
            opening: "/ep/a.mp3",
            currentPath: "/ep/b.mp3",
            currentIsOccupied: true,
            openPaths: ["/ep/a.mp3", "/ep/b.mp3"]
        )
        #expect(choice == .focusExisting)
    }

    @Test func reopeningTheCurrentFileStaysInThatWindow() {
        let choice = MacEpisodeRouting.decide(
            opening: "/ep/a.mp3",
            currentPath: "/ep/a.mp3",
            currentIsOccupied: true,
            openPaths: ["/ep/a.mp3"]
        )
        #expect(choice == .replaceCurrent)
    }

    @Test func aMultitrackWindowWithNoFileYetOpensTheNextEpisodeBesideIt() {
        let choice = MacEpisodeRouting.decide(
            opening: "/ep/a.mp3",
            currentPath: nil,
            currentIsOccupied: true,
            openPaths: []
        )
        #expect(choice == .newWindow)
    }
}
#endif
