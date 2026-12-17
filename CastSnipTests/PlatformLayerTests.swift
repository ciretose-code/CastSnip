//
//  PlatformLayerTests.swift
//  CastSnipTests
//
//  The platform layer behaves the same on the Mac and iPad: image encoding, the pasteboard,
//  colors and modifier keys.
//

import Foundation
import Testing
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import CastSnip

@MainActor
struct PlatformLayerTests {
    @Test func imagesEncodeAsJPEGAndPNGAndDecodeAgain() throws {
        let image = TestImage.solid(.red, side: 4)
        let jpeg = try #require(image.jpegRepresentation(compression: 0.85))
        #expect(jpeg.starts(with: [0xFF, 0xD8]), "JPEG SOI marker")
        let png = try #require(image.pngRepresentation())
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]), "PNG signature")
        let stored = try #require(image.archivalRepresentation())
        let back = try #require(PlatformImage(data: stored))
        #expect(back.cgImageValue != nil)
        #expect(PlatformImage(data: png)?.cgImageValue?.width ?? 0 >= 4)
    }

    @Test func imagesLoadFromAFileURL() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("platform-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try #require(TestImage.solid(.blue, side: 3).pngRepresentation()).write(to: url)
        #expect(PlatformImage.contentsOf(url) != nil)
        #expect(PlatformImage.contentsOf(url.deletingLastPathComponent().appendingPathComponent("missing.png")) == nil)
    }

    @Test func pasteboardRoundTripsTextHTMLAndImages() throws {
        let board = PlatformPasteboard.unique()
        defer { board.release() }
        board.setString("plain")
        #expect(board.string == "plain")

        let rtf = Data("{\\rtf1 hi}".utf8)
        board.setHTML("<p>hi</p>", rtf: rtf)
        #expect(board.string == "<p>hi</p>")
        #expect(board.string(for: .html) == "<p>hi</p>")
        #expect(board.data(for: .rtf) == rtf)

        let png = try #require(TestImage.solid(.green, side: 2).pngRepresentation())
        board.setImageData(png, type: .png)
        #expect(board.typeIdentifiers.contains(UTType.png.identifier))
        #expect(board.data(for: .png) == png)
    }

    @Test func srgbColorsKeepTheirComponents() throws {
        let c = PlatformColor.srgb(0x547BB5)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        #if os(macOS)
        try #require(c.usingColorSpace(.sRGB)).getRed(&r, green: &g, blue: &b, alpha: &a)
        #else
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        #endif
        #expect(abs(r - 0x54 / 255.0) < 0.001 && abs(g - 0x7B / 255.0) < 0.001 && abs(b - 0xB5 / 255.0) < 0.001 && a == 1)
    }

    @Test func separatorIsTheSystemSeparator() {
        #if os(macOS)
        #expect(PlatformColor.platformSeparator == NSColor.separatorColor)
        #else
        #expect(PlatformColor.platformSeparator == UIColor.separator)
        #endif
    }

    @Test func optionIsDownFollowsTheKeyboardOnTheMacOnly() {
        #if os(macOS)
        #expect(PlatformModifiers.optionIsDown == NSEvent.modifierFlags.contains(.option))
        #else
        #expect(!PlatformModifiers.optionIsDown)
        #endif
    }
}
