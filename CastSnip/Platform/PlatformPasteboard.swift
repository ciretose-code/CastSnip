//
//  PlatformPasteboard.swift
//  CastSnip
//
//  The general pasteboard (or a private one for tests) on the Mac and iPad: plain text,
//  HTML with an RTF copy for rich-text editors, and images.
//

import Foundation
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

final class PlatformPasteboard {
    #if os(macOS)
    let base: NSPasteboard
    init(_ base: NSPasteboard) { self.base = base }
    #else
    let base: UIPasteboard
    init(_ base: UIPasteboard) { self.base = base }
    #endif

    static var general: PlatformPasteboard {
        #if os(macOS)
        PlatformPasteboard(.general)
        #else
        PlatformPasteboard(.general)
        #endif
    }

    /// A private, uniquely named pasteboard (tests).
    static func unique() -> PlatformPasteboard {
        #if os(macOS)
        PlatformPasteboard(NSPasteboard(name: NSPasteboard.Name("castsnip-\(UUID().uuidString)")))
        #else
        PlatformPasteboard(UIPasteboard.withUniqueName())
        #endif
    }

    var string: String? {
        #if os(macOS)
        base.string(forType: .string)
        #else
        base.string
        #endif
    }

    func setString(_ s: String) {
        #if os(macOS)
        base.clearContents()
        base.setString(s, forType: .string)
        #else
        base.string = s
        #endif
    }

    /// Writes `html` as plain text and HTML, plus `rtf` when given (one item, several types).
    func setHTML(_ html: String, rtf: Data?) {
        #if os(macOS)
        base.clearContents()
        var types: [NSPasteboard.PasteboardType] = [.string, .html]
        if rtf != nil { types.append(.rtf) }
        base.declareTypes(types, owner: nil)
        base.setString(html, forType: .string)
        base.setString(html, forType: .html)
        if let rtf { base.setData(rtf, forType: .rtf) }
        #else
        var item: [String: Any] = [UTType.utf8PlainText.identifier: html, UTType.html.identifier: html]
        if let rtf { item[UTType.rtf.identifier] = rtf }
        base.setItems([item])
        #endif
    }

    /// Text stored under `type` (e.g. `.html`).
    func string(for type: UTType) -> String? {
        #if os(macOS)
        base.string(forType: NSPasteboard.PasteboardType(type.identifier))
        #else
        if let s = base.value(forPasteboardType: type.identifier) as? String { return s }
        return data(for: type).flatMap { String(data: $0, encoding: .utf8) }
        #endif
    }

    /// Ends a private pasteboard made by `unique()`.
    func release() {
        #if os(macOS)
        base.releaseGlobally()
        #else
        UIPasteboard.remove(withName: base.name)
        #endif
    }

    func data(for type: UTType) -> Data? {
        #if os(macOS)
        base.data(forType: NSPasteboard.PasteboardType(type.identifier))
        #else
        base.data(forPasteboardType: type.identifier)
        #endif
    }

    /// The data representations of this type (across all items on iPad).
    func dataItems(for type: UTType) -> [Data] {
        #if os(macOS)
        data(for: type).map { [$0] } ?? []
        #else
        base.data(forPasteboardType: type.identifier, inItemSet: nil) ?? []
        #endif
    }

    /// The identifiers of the types on the pasteboard, in its order.
    var typeIdentifiers: [String] {
        #if os(macOS)
        (base.types ?? []).map(\.rawValue)
        #else
        var seen = Set<String>()
        return (base.types(forItemSet: nil) ?? []).flatMap { $0 }.filter { seen.insert($0).inserted }
        #endif
    }

    enum ContentKind { case empty, image, file, link, text, other }

    /// What the listed types describe. Reads the type list and never the contents, so iPadOS doesn't ask to allow a paste.
    var contentKind: ContentKind {
        let identifiers = typeIdentifiers
        if identifiers.isEmpty { return .empty }
        let types = identifiers.compactMap { UTType($0) }
        func lists(_ type: UTType) -> Bool { types.contains { $0.conforms(to: type) } }
        if lists(.image) { return .image }
        // A file URL is also a URL, and a copied link usually comes with its text.
        if lists(.fileURL) { return .file }
        if lists(.url) { return .link }
        if lists(.text) { return .text }
        return .other
    }

    /// File URLs on the pasteboard (a copied file).
    var fileURLs: [URL] {
        #if os(macOS)
        (base.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        #else
        (base.urls ?? []).filter(\.isFileURL)
        #endif
    }

    /// Puts image bytes (`type`, e.g. PNG) on the pasteboard.
    func setImageData(_ data: Data, type: UTType) {
        #if os(macOS)
        base.clearContents()
        base.setData(data, forType: NSPasteboard.PasteboardType(type.identifier))
        #else
        base.setData(data, forPasteboardType: type.identifier)
        #endif
    }
}
