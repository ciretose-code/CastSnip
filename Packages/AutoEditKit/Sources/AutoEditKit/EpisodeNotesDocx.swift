import Compression
import Foundation

/// Reads a .docx directly (AppKit's .docx import drops hyperlinks): the ZIP's
/// `word/document.xml` and its relationships. Heading styles (`Heading1`…`Heading6`,
/// `Title`), list numbering, bold runs and `w:hyperlink` / HYPERLINK fields become blocks.
public enum NotesDocx {
    public static func blocks(from data: Data) -> [NotesBlock]? {
        guard let files = try? ZipReader.entries(data, wanted: ["word/document.xml", "word/_rels/document.xml.rels", "word/styles.xml"]),
              let doc = files["word/document.xml"] else { return nil }
        let rels = files["word/_rels/document.xml.rels"].map(relationships) ?? [:]
        let styles = files["word/styles.xml"].map(styleNames) ?? [:]
        let parser = DocumentParser(rels: rels, styles: styles)
        let x = XMLParser(data: doc)
        x.delegate = parser
        guard x.parse() else { return nil }
        return parser.blocks
    }

    /// Relationship id -> target URL.
    static func relationships(_ data: Data) -> [String: String] {
        final class P: NSObject, XMLParserDelegate {
            var out: [String: String] = [:]
            func parser(_ p: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
                if name == "Relationship", let id = a["Id"], let t = a["Target"] { out[id] = t }
            }
        }
        let p = P(), x = XMLParser(data: data)
        x.delegate = p
        x.parse()
        return p.out
    }

    /// Style id -> display name ("Heading3" -> "heading 3"), for documents with custom ids.
    static func styleNames(_ data: Data) -> [String: String] {
        final class P: NSObject, XMLParserDelegate {
            var out: [String: String] = [:]
            var current: String?
            func parser(_ p: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
                if name == "w:style" { current = a["w:styleId"] }
                if name == "w:name", let c = current, let v = a["w:val"] { out[c] = v }
            }
        }
        let p = P(), x = XMLParser(data: data)
        x.delegate = p
        x.parse()
        return p.out
    }

    /// "Heading3" / "heading 3" -> 3; "Title" -> 1.
    static func headingLevel(_ style: String) -> Int? {
        let s = style.lowercased().replacingOccurrences(of: " ", with: "")
        if s == "title" { return 1 }
        guard s.hasPrefix("heading"), let n = Int(s.dropFirst("heading".count)), (1...9).contains(n) else { return nil }
        return min(n, 6)
    }

    final class DocumentParser: NSObject, XMLParserDelegate {
        let rels: [String: String], styles: [String: String]
        var blocks: [NotesBlock] = []
        init(rels: [String: String], styles: [String: String]) { self.rels = rels; self.styles = styles }

        // paragraph state
        var inParagraph = false, text = "", style = "", listLevel: Int?, allBold = true, anyText = false
        var links: [EpisodeNotes.Link] = []
        var link: (url: String, start: String.Index)?
        var linkTextStart = 0
        // run state
        var runBold = false, inText = false, inInstr = false, instr = "", fieldURL: String?, fieldStart = 0
        var blank = false, numRemoved = false

        func parser(_ p: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
            switch name {
            case "w:p":
                inParagraph = true; text = ""; style = ""; listLevel = nil; numRemoved = false; allBold = true; anyText = false; links = []
            case "w:pStyle": style = a["w:val"] ?? ""
            case "w:ilvl": if !numRemoved { listLevel = Int(a["w:val"] ?? "0") ?? 0 }
            case "w:numId":
                if a["w:val"] == "0" { numRemoved = true; listLevel = nil }   // numId 0 = numbering removed
                else if !numRemoved, listLevel == nil { listLevel = 0 }
            case "w:r": runBold = false
            case "w:b": if !(a["w:val"].map { ["0", "false", "off"].contains($0) } ?? false) { runBold = true }
            case "w:t": inText = true
            case "w:tab": text += " "
            case "w:br": text += " "
            case "w:hyperlink":
                if let id = a["r:id"], let target = rels[id], let u = NotesLinks.normalized(target) {
                    link = (u, text.endIndex); linkTextStart = text.count
                }
            case "w:instrText": inInstr = true; instr = ""
            case "w:fldChar":
                if a["w:fldCharType"] == "end", let u = fieldURL { close(u, from: fieldStart); fieldURL = nil }
            default: break
            }
        }

        func parser(_ p: XMLParser, foundCharacters s: String) {
            if inText {
                text += s
                if s.contains(where: { !$0.isWhitespace }) { anyText = true; if !runBold { allBold = false } }
            } else if inInstr { instr += s }
        }

        func close(_ url: String, from start: Int) {
            let t = String(text.dropFirst(start)).trimmingCharacters(in: .whitespaces)
            links.append(.init(url: url, text: t.isEmpty ? NotesLinks.host(url) : t, label: NotesLinks.label(before: text.prefix(start))))
        }

        func parser(_ p: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch name {
            case "w:t": inText = false
            case "w:instrText":
                inInstr = false
                if let r = instr.range(of: #"HYPERLINK\s+"([^"]+)""#, options: .regularExpression) {
                    let raw = instr[r].split(separator: "\"").dropFirst().first.map(String.init) ?? ""
                    if let u = NotesLinks.normalized(raw) { fieldURL = u; fieldStart = text.count }
                }
            case "w:hyperlink":
                if let l = link { close(l.url, from: linkTextStart); link = nil }
            case "w:p":
                inParagraph = false
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { blank = true; return }
                let known = Set(links.map(\.url))
                for (r, u) in NotesLinks.bare(in: trimmed) where !known.contains(u) {
                    links.append(.init(url: u, text: NotesLinks.host(u), label: NotesLinks.label(before: trimmed[..<r.lowerBound])))
                }
                let kind: NotesBlock.Kind
                if let h = NotesDocx.headingLevel(style) ?? NotesDocx.headingLevel(styles[style] ?? "") {
                    kind = .heading(h)
                } else if let l = listLevel {
                    kind = .listItem(ordered: true, depth: l)   // numbering format isn't resolved; depth 0 counts as numbered
                } else {
                    kind = .paragraph
                }
                blocks.append(NotesBlock(kind: kind, text: trimmed.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression),
                                         links: links, bold: anyText && allBold, afterBlank: blank))
                blank = false
            default: break
            }
        }
    }
}

/// Minimal ZIP reader (stored and deflated entries), enough for .docx.
enum ZipReader {
    enum Failure: Error { case notZip, unsupported, tooLarge }
    /// Largest entry (compressed or declared uncompressed) read: the XML parts of a notes document are small.
    static let maxEntryBytes = 64 << 20

    static func entries(_ data: Data, wanted: Set<String>) throws -> [String: Data] {
        let d = [UInt8](data)
        func u16(_ i: Int) -> Int { i + 1 < d.count ? Int(d[i]) | Int(d[i + 1]) << 8 : 0 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        // end of central directory (last 64 KiB)
        var eocd = -1
        var i = d.count - 22
        while i >= max(0, d.count - 65_557) {
            if d[i] == 0x50, d[i + 1] == 0x4b, d[i + 2] == 0x05, d[i + 3] == 0x06 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw Failure.notZip }
        let count = u16(eocd + 10)
        var p = u32(eocd + 16)
        var out: [String: Data] = [:]
        for _ in 0..<count {
            guard p + 46 <= d.count, u32(p) == 0x02014b50 else { throw Failure.notZip }
            let method = u16(p + 10), csize = u32(p + 20), usize = u32(p + 24)
            let nlen = u16(p + 28), elen = u16(p + 30), clen = u16(p + 32), local = u32(p + 42)
            guard p + 46 + nlen <= d.count else { throw Failure.notZip }
            let name = String(decoding: d[(p + 46)..<(p + 46 + nlen)], as: UTF8.self)
            p += 46 + nlen + elen + clen
            guard wanted.contains(name), local + 30 <= d.count else { continue }
            let start = local + 30 + u16(local + 26) + u16(local + 28)
            // 0xFFFFFFFF marks ZIP64 (unsupported); the sizes are untrusted, so cap them before allocating.
            guard csize != 0xFFFF_FFFF, usize != 0xFFFF_FFFF else { throw Failure.unsupported }
            guard csize <= maxEntryBytes, usize <= maxEntryBytes else { throw Failure.tooLarge }
            guard start + csize <= d.count else { throw Failure.notZip }
            let body = Array(d[start..<(start + csize)])
            switch method {
            case 0:
                guard csize == usize else { throw Failure.notZip }   // stored: compressed and uncompressed sizes must agree
                out[name] = Data(body)
            case 8: out[name] = try inflate(body, size: usize)
            default: throw Failure.unsupported
            }
        }
        return out
    }

    /// Raw DEFLATE (COMPRESSION_ZLIB is raw deflate without the zlib header).
    static func inflate(_ src: [UInt8], size: Int) throws -> Data {
        // One spare byte: a stream that inflates past the declared size fills it, instead of looking exactly `size` long.
        let cap = size + 1
        var dst = [UInt8](repeating: 0, count: cap)
        let n = compression_decode_buffer(&dst, cap, src, src.count, nil, COMPRESSION_ZLIB)
        guard n > 0 || size == 0 else { throw Failure.unsupported }
        guard n == size else { throw Failure.notZip }   // the header lied about the uncompressed size
        return Data(dst.prefix(n))
    }
}
