//
//  PlatformImage.swift
//  CastSnip
//
//  NSImage on the Mac, UIImage on iPad, with the few conversions the app needs.
//  The Mac paths keep their original encoders (NSBitmapImageRep), so the bytes written
//  into ID3 tags and the show artwork don't change.
//

import SwiftUI
#if os(macOS)
import AppKit
typealias PlatformImage = NSImage
#else
import UIKit
typealias PlatformImage = UIImage
#endif

extension PlatformImage {
    func toSwiftUIImage() -> Image {
        Image(platformImage: self)
    }

    static func systemImage(named: String, accessibilityDescription: String? = nil) -> PlatformImage? {
        #if os(macOS)
        NSImage(systemSymbolName: named, accessibilityDescription: accessibilityDescription)
        #else
        UIImage(systemName: named)
        #endif
    }

    /// The image file at `url` (UIImage has no URL initializer).
    static func contentsOf(_ url: URL) -> PlatformImage? {
        #if os(macOS)
        NSImage(contentsOf: url)
        #else
        UIImage(contentsOfFile: url.path)
        #endif
    }

    /// JPEG bytes at `compression` (0…1).
    func jpegRepresentation(compression: Double) -> Data? {
        #if os(macOS)
        guard let tiff = tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .jpeg, properties: [.compressionFactor: compression])
        #else
        return jpegData(compressionQuality: compression)
        #endif
    }

    /// PNG bytes.
    func pngRepresentation() -> Data? {
        #if os(macOS)
        guard let tiff = tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
        #else
        return pngData()
        #endif
    }

    /// Lossless bytes for local storage (TIFF on the Mac as before, PNG on iPad). Both
    /// platforms read either back with `PlatformImage(data:)`.
    func archivalRepresentation() -> Data? {
        #if os(macOS)
        tiffRepresentation
        #else
        pngData()
        #endif
    }

    /// The bitmap, for Core Graphics and Vision.
    var cgImageValue: CGImage? {
        #if os(macOS)
        cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        if let cgImage { return cgImage }
        let r = UIGraphicsImageRenderer(size: size, format: { let f = UIGraphicsImageRendererFormat(); f.scale = scale; return f }())
        return r.image { _ in draw(at: .zero) }.cgImage
        #endif
    }
}

extension Image {
    init(platformImage: PlatformImage) {
        #if os(macOS)
        self.init(nsImage: platformImage)
        #else
        self.init(uiImage: platformImage)
        #endif
    }
}
