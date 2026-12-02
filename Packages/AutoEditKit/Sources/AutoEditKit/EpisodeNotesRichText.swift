#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import Foundation

#if os(macOS) || canImport(UIKit)
#if os(macOS)
typealias NotesFont = NSFont
#else
typealias NotesFont = UIFont
#endif

extension EpisodeNotes {
    public enum LoadError: Error, LocalizedError {
        case unsupported(String), unreadable(String), empty(String)
        public var errorDescription: String? {
            switch self {
            case .unsupported(let n): "\(n) isn't a notes document CastSnip can read. Download the Google Doc as Markdown (.md), Word (.docx), Web Page (.html), Rich Text (.rtf) or Plain Text (.txt)."
            case .unreadable(let n): "Couldn't read \(n)."
            case .empty(let n): "No topics found in \(n). Topics are found from headings, bold lines or numbered items, with their links."
            }
        }
    }

    /// Read and parse a notes file (read-only). Markdown and plain text are parsed directly;
    /// .docx, .html, .rtf and .doc go through NSAttributedString (headings from heading
    /// styles or larger type, bold paragraphs, list items, link attributes).
    /// Call on the main thread for HTML (AppKit's and UIKit's HTML import require it).
    /// iOS has no Word importer: .docx is read directly (`NotesDocx`) and .doc is unsupported.
    public static func load(_ url: URL, now: Date = Date()) throws -> EpisodeNotes {
        let name = url.lastPathComponent
        guard let format = format(forExtension: url.pathExtension) else { throw LoadError.unsupported(name) }
        guard let data = try? Data(contentsOf: url) else { throw LoadError.unreadable(name) }
        let blocks: [NotesBlock]
        switch format {
        case .markdown, .text:
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) else {
                throw LoadError.unreadable(name)
            }
            blocks = NotesMarkdown.blocks(from: text)
        case .docx:
            // read directly: AppKit's .docx import drops hyperlinks
            blocks = try NotesDocx.blocks(from: data) ?? NotesRichText.blocks(from: data, format: format, name: name)
        case .html, .rtf, .doc:
            blocks = try NotesRichText.blocks(from: data, format: format, name: name)
        }
        let topics = NotesOutline.topics(from: blocks)
        guard !topics.isEmpty else { throw LoadError.empty(name) }
        return EpisodeNotes(fileName: name, sha256: sha256(data), sourceFormat: format, attached: now, topics: topics)
    }
}

public enum NotesRichText {
    /// The attributed-string importer for a format (nil: this platform can't import it).
    static func documentType(for format: EpisodeNotes.Format) -> NSAttributedString.DocumentType? {
        switch format {
        case .html: .html
        case .rtf: .rtf
        case .markdown, .text: .plain
        #if os(macOS)
        case .docx: .officeOpenXML
        case .doc: .docFormat
        #else
        case .docx, .doc: nil
        #endif
        }
    }

    public static func blocks(from data: Data, format: EpisodeNotes.Format, name: String = "notes") throws -> [NotesBlock] {
        guard let type = documentType(for: format) else { throw EpisodeNotes.LoadError.unsupported(name) }
        var options: [NSAttributedString.DocumentReadingOptionKey: Any] = [.documentType: type]
        if type == .html { options[.characterEncoding] = String.Encoding.utf8.rawValue }
        guard let s = try? NSAttributedString(data: data, options: options, documentAttributes: nil) else {
            throw EpisodeNotes.LoadError.unreadable(name)
        }
        return blocks(from: s)
    }

    /// Point size of a `.font` attribute value (NSFont on macOS, UIFont on iOS).
    static func pointSize(_ font: Any?) -> CGFloat? { (font as? NotesFont)?.pointSize }

    /// Whether a `.font` attribute value is a bold face.
    static func isBold(_ font: Any?) -> Bool {
        guard let font = font as? NotesFont else { return false }
        #if os(macOS)
        return NSFontManager.shared.traits(of: font).contains(.boldFontMask) || font.fontDescriptor.symbolicTraits.contains(.bold)
        #else
        return font.fontDescriptor.symbolicTraits.contains(.traitBold)
        #endif
    }

    /// Heading level from a paragraph style (AppKit only; UIKit's styles carry none, so
    /// headings there come from larger type).
    static func headerLevel(_ style: NSParagraphStyle?) -> Int {
        #if os(macOS)
        return style?.headerLevel ?? 0
        #else
        return 0
        #endif
    }

    /// Paragraphs of an attributed string as blocks.
    public static func blocks(from s: NSAttributedString) -> [NotesBlock] {
        let ns = s.string as NSString
        struct Para { var range: NSRange; var text: String }
        var paras: [Para] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byParagraphs]) { sub, r, _, _ in
            paras.append(Para(range: r, text: sub ?? ""))
        }
        // body size = the size with the most characters
        var sizes: [CGFloat: Int] = [:]
        s.enumerateAttribute(.font, in: NSRange(location: 0, length: s.length)) { v, r, _ in
            let size = (pointSize(v) ?? 12).rounded()
            sizes[size, default: 0] += r.length
        }
        let body = sizes.max { $0.value < $1.value }?.key ?? 12
        func size(_ r: NSRange) -> CGFloat {
            var m: CGFloat = 0
            s.enumerateAttribute(.font, in: r) { v, sub, _ in
                let text = ns.substring(with: sub)
                if text.contains(where: { !$0.isWhitespace }) { m = max(m, (pointSize(v) ?? body).rounded()) }
            }
            return m
        }
        let headingSizes = Set(paras.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }.map { size($0.range) })
            .filter { $0 >= body + 1 }.sorted(by: >)

        var out: [NotesBlock] = []
        var blank = false
        for p in paras {
            let trimmed = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "\u{FFFC}" { blank = true; continue }
            var links: [EpisodeNotes.Link] = []
            var bold = true
            s.enumerateAttributes(in: p.range) { attrs, r, _ in
                let text = ns.substring(with: r)
                if text.contains(where: { !$0.isWhitespace }) {
                    if !isBold(attrs[.font]) { bold = false }
                }
                let raw: String? = (attrs[.link] as? URL)?.absoluteString ?? (attrs[.link] as? String)
                if let raw, let u = NotesLinks.normalized(raw) {
                    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let before = ns.substring(with: NSRange(location: p.range.location, length: r.location - p.range.location))
                    if let i = links.lastIndex(where: { $0.url == u }), i == links.count - 1 {
                        links[i].text += text      // one link split over runs
                        links[i].text = links[i].text.trimmingCharacters(in: .whitespaces)
                    } else {
                        links.append(.init(url: u, text: t.isEmpty ? NotesLinks.host(u) : t, label: NotesLinks.label(before: Substring(before))))
                    }
                }
            }
            // bare URLs typed as text
            let known = Set(links.map(\.url))
            for (r, u) in NotesLinks.bare(in: trimmed) where !known.contains(u) {
                links.append(.init(url: u, text: NotesLinks.host(u), label: NotesLinks.label(before: trimmed[..<r.lowerBound])))
            }
            let style = s.attribute(.paragraphStyle, at: p.range.location, effectiveRange: nil) as? NSParagraphStyle
            var kind: NotesBlock.Kind = .paragraph
            var text = trimmed
            let sz = size(p.range)
            if headerLevel(style) > 0 {
                kind = .heading(headerLevel(style))
            } else if let i = headingSizes.firstIndex(of: sz), trimmed.count <= 200 {
                kind = .heading(i + 1)
            } else if let lists = style?.textLists, !lists.isEmpty {
                let marker = lists.last!.markerFormat
                let ordered = ![NSTextList.MarkerFormat.disc, .circle, .square, .hyphen, .box, .check, .diamond].contains(marker)
                kind = .listItem(ordered: ordered, depth: lists.count - 1)
            }
            // list markers rendered into the text ("\t1.\t", "•\t")
            if let m = text.range(of: #"^(\d{1,3}[\.\)]|[•◦▪‣\-–*])\s+"#, options: .regularExpression) {
                if case .paragraph = kind { kind = .listItem(ordered: text.first?.isNumber ?? false, depth: 0) }
                text = String(text[m.upperBound...])
            }
            out.append(NotesBlock(kind: kind, text: text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression),
                                  links: links, bold: bold, afterBlank: blank))
            blank = false
        }
        return out
    }
}
#endif
