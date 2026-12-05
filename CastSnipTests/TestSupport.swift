//
//  TestSupport.swift
//  CastSnipTests
//
//  Test helpers for the Mac and iPad: solid-color images, and what the test host can do.
//

#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import CastSnip

enum TestImage {
    /// A `side` x `side` point image filled with `color`.
    static func solid(_ color: PlatformColor, side: CGFloat) -> PlatformImage {
        #if os(macOS)
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        color.setFill()
        NSRect(x: 0, y: 0, width: side, height: side).fill()
        image.unlockFocus()
        return image
        #else
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        }
        #endif
    }

    /// An empty image of the given size (no pixels drawn on the Mac).
    static func blank(side: CGFloat) -> PlatformImage {
        #if os(macOS)
        NSImage(size: NSSize(width: side, height: side))
        #else
        solid(.clear, side: side)
        #endif
    }
}

import NaturalLanguage

/// What the test host can do (the iPad simulator lacks some on-device assets).
enum TestHost {
    /// NLTagger part-of-speech tags work (spoken title phrases need them). The iPad simulator
    /// has no linguistic assets, so taggers return nothing there; the Mac and devices have them.
    static let hasLexicalTagger: Bool = {
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = "Solar lamps are bright"
        var tags: [NLTag] = []
        tagger.enumerateTags(in: tagger.string!.startIndex..<tagger.string!.endIndex, unit: .word, scheme: .lexicalClass,
                             options: [.omitWhitespace]) { tag, _ in
            if let tag { tags.append(tag) }
            return true
        }
        return tags.contains(.noun)
    }()
}
