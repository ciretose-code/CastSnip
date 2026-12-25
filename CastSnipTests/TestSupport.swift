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
import UniformTypeIdentifiers
@testable import CastSnip

extension PlatformPasteboard {
    /// A copied web link: the URL with its plain text, as browsers write it.
    func setLink(_ link: String) {
        #if os(macOS)
        base.clearContents()
        base.declareTypes([.URL, .string], owner: nil)
        base.setString(link, forType: .URL)
        base.setString(link, forType: .string)
        #else
        base.setItems([[UTType.url.identifier: URL(string: link)!, UTType.utf8PlainText.identifier: link]])
        #endif
    }
}

enum TestImage {
    /// A `side` x `side` point image filled with `color`.
    static func solid(_ color: PlatformColor, side: CGFloat) -> PlatformImage {
        #if os(macOS)
        // An explicit sRGB bitmap: `lockFocus` draws in the current display's color space,
        // which makes exact pixel comparisons depend on the monitor.
        let pixels = Int(side)
        let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: pixels, height: pixels))
        return NSImage(cgImage: context.makeImage()!, size: NSSize(width: side, height: side))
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

@MainActor
extension EditDrafts {
    /// When the readable kept draft last changed.
    func keptDate(for url: URL) -> Date? {
        if case .readable(let date) = keptStatus(for: url) { return date }
        return nil
    }
}
