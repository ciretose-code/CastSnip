//
//  TestImages.swift
//  CastSnipTests
//
//  Small solid-color images for tests, on the Mac (NSImage) and iPad (UIImage).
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
