#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import Foundation
import PDFKit

#if os(macOS) || canImport(UIKit)
#if os(macOS)
typealias NotesFont = NSFont
#else
typealias NotesFont = UIFont
#endif

extension EpisodeNotes {
    public struct GoogleDocLink: Sendable, Equatable {
        public let id: String
        public let resourceKey: String?
        public let exportURL: URL

        fileprivate static func parse(_ fields: [String: Any], invalid: LoadError) throws -> Self {
            var urlID: String?
            var urlKey: String?
            if let address = fields["url"] {
                guard let address = address as? String, let parts = URLComponents(string: address),
                      parts.scheme?.lowercased() == "https", parts.host?.lowercased() == "docs.google.com",
                      parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
                      let path = parts.percentEncodedPath.range(of: #"^/document/(?:u/[0-9]+/)?d/[A-Za-z0-9_-]+(?=/|$)"#,
                                                                options: .regularExpression) else { throw invalid }
                urlID = parts.percentEncodedPath[path].split(separator: "/").last.map(String.init)
                let keys = (parts.queryItems ?? []).filter { $0.name == "resourcekey" && $0.value?.isEmpty == false }
                if let key = keys.first {
                    guard keys.count == 1, let value = key.value, validToken(value) else { throw invalid }
                    urlKey = value
                }
            }

            let id: String?
            if let direct = fields["doc_id"] {
                id = direct as? String
            } else if let resource = fields["resource_id"] {
                guard let value = resource as? String else { throw invalid }
                id = value.hasPrefix("document:") ? String(value.dropFirst("document:".count)) : value
            } else {
                id = urlID
            }
            guard let id, validToken(id) else { throw invalid }
            var resourceKey = urlKey
            for field in ["resource_key", "resourcekey"] {
                guard let key = fields[field] else { continue }
                guard let key = key as? String else { throw invalid }
                if key.isEmpty { continue }
                guard validToken(key) else { throw invalid }
                resourceKey = key
            }
            let base = "https://docs.google.com/document/d/\(id)/export?format=md"
            let keyQuery = resourceKey.map { "&resourcekey=\($0)" } ?? ""
            guard let exportURL = URL(string: base + keyQuery) else { throw invalid }
            return Self(id: id, resourceKey: resourceKey, exportURL: exportURL)
        }

        private static func validToken(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
            }
        }
    }

    fileprivate enum ContentKind: String, Sendable {
        case zip = "ZIP archive", pdf = "PDF", rtf = "Rich Text", html = "HTML"
        case compound = "OLE compound document", wave = "WAV audio"
        case text = "text", binary = "binary data", metadata = "malformed Google Docs link metadata"
        case unknown = "unknown content"
    }

    public struct FileDetails: Sendable {
        public let name: String
        public let byteCount: Int?
        fileprivate var kind: ContentKind = .unknown

        public init(name: String, byteCount: Int? = nil) {
            self.name = name
            self.byteCount = byteCount
        }

        fileprivate var fileExtension: String { (name as NSString).pathExtension.lowercased() }

        fileprivate var description: String {
            let ext = fileExtension.isEmpty ? "no extension" : ".\(fileExtension)"
            let size = byteCount.map { "\($0) bytes" } ?? "size unavailable"
            return "\(name) (\(ext), \(size), \(kind.rawValue))"
        }
    }

    public enum LoadError: Error, LocalizedError {
        case unsupported(FileDetails), unreadable(FileDetails, underlying: Error? = nil), empty(String)
        case googleDoc(GoogleDocLink), invalidGoogleDoc(FileDetails), tooLarge(FileDetails)
        public var errorDescription: String? {
            switch self {
            case .unsupported(let file): "\(file.description) isn't a notes document CastSnip can read. Download the Google Doc as Markdown (.md), Word (.docx), Web Page (.html), Rich Text (.rtf) or Plain Text (.txt)."
            case .unreadable(let file, _): "Couldn't read \(file.description)."
            case .empty(let n): "No topics found in \(n). Topics are found from headings, bold lines or numbered items, with their links."
            case .googleDoc: "This file links to a Google Doc."
            case .invalidGoogleDoc(let file): "\(file.description) doesn't contain a valid Google Docs link."
            case .tooLarge(let file): "\(file.description) exceeds the 50 MB limit for notes files."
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
        return try load(readFile(url, fileName: name), fileName: name, now: now)
    }

    /// Check the on-disk size before opening, then bound the read even if the file grows.
    public static func readFile(_ url: URL, fileName: String) throws -> Data {
        let limit = 50_000_000
        var file = FileDetails(name: fileName)
        do {
            let values = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            file = FileDetails(name: fileName, byteCount: values.fileSize)
            if let size = file.byteCount, size > limit { throw LoadError.tooLarge(file) }
            guard values.isRegularFile == true else { throw LoadError.unreadable(file) }

            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var data = try handle.read(upToCount: 4096) ?? Data()
            file.kind = signature(of: data) ?? (data.contains(0) ? .binary : .unknown)
            if file.kind == .wave { throw LoadError.unsupported(file) }
            while data.count <= limit {
                let count = min(1_048_576, limit + 1 - data.count)
                guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { return data }
                data.append(chunk)
            }
            var oversized = FileDetails(name: fileName, byteCount: data.count)
            oversized.kind = file.kind
            throw LoadError.tooLarge(oversized)
        } catch let error as LoadError {
            throw error
        } catch {
            throw LoadError.unreadable(file, underlying: error)
        }
    }

    /// Parse bytes that have already been read from a notes file.
    public static func load(_ data: Data, fileName name: String, now: Date = Date()) throws -> EpisodeNotes {
        var file = FileDetails(name: name, byteCount: data.count)
        let extensionFormat = format(forExtension: file.fileExtension)
        let allowsHTMLFragments = extensionFormat != .markdown && extensionFormat != .text
        file.kind = signature(of: data, allowsHTMLFragments: allowsHTMLFragments) ?? .unknown
        let format: Format
        let blocks: [NotesBlock]
        switch file.kind {
        case .zip:
            format = .docx
            if let word = NotesDocx.blocks(from: data) {
                blocks = word
            } else if extensionFormat == .docx {
                blocks = try NotesRichText.blocks(from: data, format: format, file: file)
            } else {
                throw LoadError.unsupported(file)
            }
        case .pdf:
            guard let pdf = PDFDocument(data: data), !pdf.isLocked else { throw LoadError.unreadable(file) }
            format = .text
            if let rich = NotesRichText.pdfBlocks(from: pdf),
               let notes = try? makeNotes(rich, data: data, format: format, file: file, now: now) {
                return notes
            }
            let text = (0..<pdf.pageCount).compactMap { pdf.page(at: $0)?.string }.joined(separator: "\n\n")
            blocks = NotesMarkdown.blocks(from: text)
        case .rtf:
            format = .rtf
            blocks = try NotesRichText.blocks(from: data, format: format, file: file)
        case .html:
            format = .html
            blocks = try NotesRichText.blocks(from: data, format: format, file: file)
        case .wave:
            throw LoadError.unsupported(file)
        default:
            let isGoogleDoc = file.fileExtension == "gdoc"
            if let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               isGoogleDoc || ["doc_id", "resource_id", "url"].contains(where: { fields[$0] != nil }) {
                file.kind = .metadata
                throw LoadError.googleDoc(try GoogleDocLink.parse(fields, invalid: .invalidGoogleDoc(file)))
            }
            let utf8 = String(data: data, encoding: .utf8)
            if isGoogleDoc, let utf8, !utf8.contains("\0"),
               utf8.range(of: #"^\uFEFF?\s*\{\s*(?:"|$)"#, options: .regularExpression) != nil {
                file.kind = .metadata
                throw LoadError.invalidGoogleDoc(file)
            }
            format = extensionFormat ?? .text
            if file.kind == .unknown {
                file.kind = utf8 != nil && !data.contains(0) ? .text : .binary
            }
            switch format {
            case .markdown, .text:
                if extensionFormat == nil {
                    guard file.kind == .text, let utf8 else { throw LoadError.unsupported(file) }
                    blocks = NotesMarkdown.blocks(from: utf8)
                } else {
                    guard let text = utf8 ?? String(data: data, encoding: .windowsCP1252) else {
                        throw LoadError.unreadable(file)
                    }
                    blocks = NotesMarkdown.blocks(from: text)
                }
            case .docx:
                blocks = try NotesDocx.blocks(from: data) ?? NotesRichText.blocks(from: data, format: format, file: file)
            case .html, .rtf, .doc:
                blocks = try NotesRichText.blocks(from: data, format: format, file: file)
            }
        }
        do {
            return try makeNotes(blocks, data: data, format: format, file: file, now: now)
        } catch LoadError.empty where !allowsHTMLFragments && format == extensionFormat && startsWithHTML(data) {
            file.kind = .html
            let htmlBlocks = try NotesRichText.blocks(from: data, format: .html, file: file)
            return try makeNotes(htmlBlocks, data: data, format: .html, file: file, now: now)
        }
    }

    fileprivate static func signature(of data: Data, allowsHTMLFragments: Bool = true) -> ContentKind? {
        if data.starts(with: [0x50, 0x4b, 0x03, 0x04]) || data.starts(with: [0x50, 0x4b, 0x05, 0x06]) { return .zip }
        if data.starts(with: "%PDF".utf8) { return .pdf }
        if data.starts(with: #"{\rtf"#.utf8) { return .rtf }
        if data.starts(with: [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]) { return .compound }
        if data.starts(with: "RIFF".utf8), data.dropFirst(8).starts(with: "WAVE".utf8) { return .wave }
        if startsWithHTML(data, allowsFragments: allowsHTMLFragments) { return .html }
        return nil
    }

    public static func startsWithHTML(_ data: Data) -> Bool {
        startsWithHTML(data, allowsFragments: true)
    }

    private static func startsWithHTML(_ data: Data, allowsFragments: Bool) -> Bool {
        let prefix = String(decoding: data.prefix(4096), as: UTF8.self)
        let tags = allowsFragments ? "html|head|body|meta|title|div|p|h[1-6]|ul|ol|table|form|script|style" : "html"
        let start = #"(?is)^\uFEFF?\s*(?:<!--.*?-->\s*)*(?:<!doctype\s+html|<(?:\#(tags)))(?=[\s/>])"#
        return prefix.range(of: start, options: .regularExpression) != nil
    }

    private static func makeNotes(_ blocks: [NotesBlock], data: Data, format: Format, file: FileDetails, now: Date) throws -> EpisodeNotes {
        let topics = NotesOutline.topics(from: blocks)
        guard !topics.isEmpty else {
            let ext = file.fileExtension
            let includesDetails = ext == "gdoc" || !fileExtensions.contains(ext)
            throw LoadError.empty(includesDetails ? file.description : file.name)
        }
        return EpisodeNotes(fileName: file.name, sha256: sha256(data), sourceFormat: format, attached: now, topics: topics)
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
        var file = EpisodeNotes.FileDetails(name: name, byteCount: data.count)
        file.kind = EpisodeNotes.signature(of: data) ?? .unknown
        return try blocks(from: data, format: format, file: file)
    }

    fileprivate static func blocks(from data: Data, format: EpisodeNotes.Format, file: EpisodeNotes.FileDetails) throws -> [NotesBlock] {
        guard let type = documentType(for: format) else { throw EpisodeNotes.LoadError.unsupported(file) }
        var options: [NSAttributedString.DocumentReadingOptionKey: Any] = [.documentType: type]
        if type == .html { options[.characterEncoding] = String.Encoding.utf8.rawValue }
        guard let s = try? NSAttributedString(data: data, options: options, documentAttributes: nil) else {
            throw EpisodeNotes.LoadError.unreadable(file)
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

    /// PDF text with annotation links applied to the text selected by each link's rectangle.
    /// Measure heading sizes across the whole document, including pages without headings.
    fileprivate static func pdfBlocks(from pdf: PDFDocument) -> [NotesBlock]? {
        let document = NSMutableAttributedString(string: "")
        var hasLinks = false
        for index in 0..<pdf.pageCount {
            guard let page = pdf.page(at: index) else { continue }
            let text = NSMutableAttributedString(attributedString: page.attributedString
                                                 ?? NSAttributedString(string: page.string ?? ""))
            for annotation in page.annotations {
                guard let url = annotation.url, NotesLinks.normalized(url.absoluteString) != nil,
                      let selection = page.selection(for: annotation.bounds) else { continue }
                for index in 0..<selection.numberOfTextRanges(on: page) {
                    let range = selection.range(at: index, on: page)
                    guard range.location <= text.length, range.length <= text.length - range.location,
                          range.length > 0 else { continue }
                    text.addAttribute(.link, value: url, range: range)
                }
            }
            text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, stop in
                if value != nil { hasLinks = true; stop.pointee = true }
            }
            if document.length > 0 { document.append(NSAttributedString(string: "\n\n")) }
            document.append(text)
        }
        let blocks = blocks(from: document)
        // Uniform unlinked text retains the plain-text parser's Markdown and list handling.
        guard hasLinks || blocks.contains(where: { block in
            if case .heading = block.kind { return true }
            return block.bold
        }) else { return nil }
        return blocks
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
