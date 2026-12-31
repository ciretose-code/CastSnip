import AppKit
import CoreText
import PDFKit
import XCTest
@testable import AutoEditKit

/// Synthetic notes documents only (no real show notes, no network).
final class EpisodeNotesTests: XCTestCase {
    let cardsMarkdown = """
        # Example Show — Topics

        **Date:** some day

        Intro paragraph with no link.

        # Cards

        ## Group One

        ### 1. Lighthouse keepers adopt solar lamps
        - **Hook:** Coastal lamps switch to panels.
        - **Primary source:** https://example.com/lamps/primary
        - **Chapter link:** https://news.example.org/lamps-story.
        - **Other:** https://example.com/lamps/primary

        ### 2. Bakery ovens reach the cloud
        - **Hook:** Ovens with accounts.
        - Read [the oven article](https://ovens.example.net/a?id=1) for more.

        ## Group Two

        ### 3. A topic with no link yet
        Short note about penguins.
        """

    func testMarkdownCardsUseTheDeepestLinkedHeadingLevel() {
        let n = EpisodeNotes.parse(markdown: cardsMarkdown)
        XCTAssertEqual(n.topics.map(\.heading), ["Lighthouse keepers adopt solar lamps", "Bakery ovens reach the cloud", "A topic with no link yet"])
        // the labelled chapter link comes first; trailing period dropped; duplicates removed
        XCTAssertEqual(n.topics[0].links.map(\.url), ["https://news.example.org/lamps-story", "https://example.com/lamps/primary"])
        XCTAssertEqual(n.topics[0].links[0].label, "Chapter link")
        XCTAssertEqual(n.topics[1].links, [.init(url: "https://ovens.example.net/a?id=1", text: "the oven article")])
        XCTAssertTrue(n.topics[2].body.contains("penguins"))
        XCTAssertTrue(n.topics[0].body.contains("Coastal lamps"))
    }

    /// The show's own layout: segment marker lines (Intro, Followup, a host's name, fun
    /// segments) with pasted story briefs (a heading each, then the same template
    /// sub-headings), links typed above a brief, and a pasted HTML chapter list at the end.
    func testSegmentMarkersAndTemplateSubheadings() {
        func brief(_ title: String, _ link: String) -> String {
            """
            ## \(title)
            Category: Consumer
            Primary source: Example Wire / https://wire.example/\(link)
            Chapter link: https://news.example.org/\(link)
            ### Fact Spine
            1. What happened: something about \(title.lowercased()).
            ### Say Carefully
            1. Careful words.
            ### Producer Notes
            A note.
            ### Metadata URLs
            1. https://news.example.org/\(link)
            """
        }
        let md = """
            Intro
            Holiday road trip!
            https://travel.example/trip

            Followup

            Eric
            https://vendor.example/incident-update
            **Podcast Brief: Vendor Backend Incident**
            The vendor disclosed an incident.
            ### 1. How It Happened
            1. Initial vector.

            Jon
            \(brief("Trailer brakes take Bluetooth commands", "brakes"))
            \(brief("Chat app blocks screen-reading agents", "chat"))

            Eric Fun
            https://space.example/rover
            \(brief("Rover radios go quiet", "rover"))

            Jfun
            \(brief("Teeth tell a rainforest story", "teeth"))
            <ul>
            <li>0:00 - Intro</li>
            <li>1:00 - <a href="https://elsewhere.example/x">Old</a></li>
            </ul>
            """
        let n = EpisodeNotes.parse(markdown: md)
        XCTAssertEqual(n.topics.map(\.heading), ["Holiday road trip!", "Vendor Backend Incident", "Trailer brakes take Bluetooth commands",
                                                 "Chat app blocks screen-reading agents", "Rover radios go quiet", "Teeth tell a rainforest story"])
        XCTAssertEqual(n.topics.map(\.segment), ["Intro", "Eric", "Jon", "Jon", "Eric Fun", "Jfun"])
        XCTAssertEqual(n.topics[1].links.first?.url, "https://vendor.example/incident-update")
        // the labelled chapter link leads, also over a link typed above the brief
        XCTAssertEqual(n.topics[2].links.first?.url, "https://news.example.org/brakes")
        XCTAssertEqual(n.topics[2].links.first?.label, "Chapter link")
        XCTAssertEqual(n.topics[4].links.prefix(2).map(\.url), ["https://news.example.org/rover", "https://space.example/rover"])
        XCTAssertEqual(n.topics[4].links.first?.label, "Chapter link")
        XCTAssertFalse(n.topics[5].links.contains { $0.url.contains("elsewhere") }, "pasted HTML is not part of the notes")
        XCTAssertTrue(n.topics[2].text.contains("Fact Spine") || n.topics[2].text.contains("something about"))
    }

    func testChapterLinkVisibleTextTakesPriorityIncludingDuplicates() {
        for earlierLink in ["", "[Earlier article](https://a.example/chapter)\n"] {
            let md = """
                ## Solar lamps
                [Source](https://a.example/source)
                \(earlierLink)[Chapter link](https://a.example/chapter)
                ## Bakery ovens
                https://b.example/ovens
                """
            let blocks = NotesMarkdown.blocks(from: md)
            let designated = blocks.flatMap(\.links).last { $0.text == "Chapter link" }
            XCTAssertEqual(designated?.url, "https://a.example/chapter")
            XCTAssertNil(designated?.label)
            let topics = EpisodeNotes.parse(markdown: md).topics
            XCTAssertEqual(topics.map(\.heading), ["Solar lamps", "Bakery ovens"])
            XCTAssertEqual(topics.first?.links.map(\.url), ["https://a.example/chapter", "https://a.example/source"])
        }
    }

    func testBoldLinesNumberedItemsAndPlainText() {
        let bold = """
            Show notes

            **Lighthouse keepers adopt solar lamps**
            Some words. [Story](https://a.example/one)

            **Bakery ovens reach the cloud:**
            https://b.example/two
            """
        XCTAssertEqual(EpisodeNotes.parse(markdown: bold).topics.map(\.heading), ["Lighthouse keepers adopt solar lamps", "Bakery ovens reach the cloud"])

        let numbered = """
            Topics this week
            1. Lighthouse keepers adopt solar lamps - https://a.example/one
               - extra https://a.example/extra
            2) Bakery ovens reach the cloud <https://b.example/two>
            """
        let n = EpisodeNotes.parse(markdown: numbered)
        XCTAssertEqual(n.topics.map(\.heading), ["Lighthouse keepers adopt solar lamps", "Bakery ovens reach the cloud"])
        XCTAssertEqual(n.topics[0].links.map(\.url), ["https://a.example/one", "https://a.example/extra"])

        let plain = """
            Lighthouse keepers adopt solar lamps
            https://a.example/one
            Bakery ovens reach the cloud
            www.b.example/two
            """
        let p = EpisodeNotes.parse(markdown: plain, sourceFormat: .text)
        XCTAssertEqual(p.topics.map(\.heading), ["Lighthouse keepers adopt solar lamps", "Bakery ovens reach the cloud"])
        XCTAssertEqual(p.topics[1].links.first?.url, "https://www.b.example/two")

        // no structure at all: each linked line is a topic
        let loose = "See https://a.example/one\n\nAlso [Ovens](https://b.example/two)"
        XCTAssertEqual(EpisodeNotes.parse(markdown: loose).topics.count, 2)
    }

    func testGoogleRedirectsEscapesAndSetextHeadings() {
        let md = """
            Lamps \\- solar
            ---------------
            [Lamp story](https://www.google.com/url?q=https://news.example.org/lamps&sa=D&ust=1)

            Ovens
            -----
            Body https://ovens.example.net/x).
            """
        let n = EpisodeNotes.parse(markdown: md)
        XCTAssertEqual(n.topics.map(\.heading), ["Lamps - solar", "Ovens"])
        XCTAssertEqual(n.topics[0].links.first?.url, "https://news.example.org/lamps")
        XCTAssertEqual(n.topics[1].links.first?.url, "https://ovens.example.net/x")
        XCTAssertNil(NotesLinks.normalized("mailto:x@example.com"))
    }

    func testAWrappedHeadingIsOneTopic() {
        let md = """
            ## Lighthouse keepers adopt solar lamps along
            ## the northern coast
            https://a.example/lamps

            ## Penguins learn to type
            ## Bakery ovens reach the cloud
            https://b.example/ovens

            ## Tall ship sails again
            ## iPhone cases float
            https://c.example/cases
            """
        let blocks = NotesMarkdown.blocks(from: md)
        XCTAssertEqual(blocks.prefix(2).map(\.kind), [.heading(2), .heading(2)], "the heading arrives as two blocks")
        XCTAssertEqual(EpisodeNotes.parse(markdown: md).topics.map(\.heading),
                       ["Lighthouse keepers adopt solar lamps along the northern coast", "Penguins learn to type",
                        "Bakery ovens reach the cloud", "Tall ship sails again", "iPhone cases float"])

        let bold = """
            **Storms close the pier and**
            **Ferry Crews Rest**
            https://d.example/pier

            **Bakery ovens reach the cloud**
            https://b.example/ovens
            """
        XCTAssertEqual(EpisodeNotes.parse(markdown: bold).topics.map(\.heading),
                       ["Storms close the pier and Ferry Crews Rest", "Bakery ovens reach the cloud"])

        // Word: two heading paragraphs
        func p(_ t: String) -> String { "<w:p><w:pPr><w:pStyle w:val=\"Heading2\"/></w:pPr><w:r><w:t>\(t)</w:t></w:r></w:p>" }
        let xml = "<w:document xmlns:w=\"w\"><w:body>"
            + p("Lighthouse keepers adopt solar lamps along") + p("the northern coast https://a.example/lamps")
            + p("Penguins learn to type") + p("Bakery ovens reach the cloud https://b.example/ovens") + "</w:body></w:document>"
        let parser = NotesDocx.DocumentParser(rels: [:], styles: [:])
        let x = XMLParser(data: Data(xml.utf8))
        x.delegate = parser
        XCTAssertTrue(x.parse())
        XCTAssertEqual(parser.blocks.count, 4)
        let topics = NotesOutline.topics(from: parser.blocks)
        XCTAssertEqual(topics.map(\.heading), ["Lighthouse keepers adopt solar lamps along the northern coast", "Penguins learn to type",
                                               "Bakery ovens reach the cloud"])
        XCTAssertEqual(topics.map { $0.links.map(\.url) }, [["https://a.example/lamps"], [], ["https://b.example/ovens"]])
    }

    func testLowercaseHeadingAfterBlankOrDividerStartsAnotherTopic() {
        for separator in ["\n\n", "\n---\n", "\n\n---\n\n"] {
            let md = "## Ferry timetable" + separator + "## e-bikes return\nhttps://a.example/bikes"
            let blocks = NotesMarkdown.blocks(from: md)
            XCTAssertEqual(blocks.prefix(2).map(\.kind), [.heading(2), .heading(2)])
            XCTAssertTrue(blocks[1].afterBlank)
            let topics = EpisodeNotes.parse(markdown: md).topics
            XCTAssertEqual(topics.map(\.heading), ["Ferry timetable", "e-bikes return"])
            XCTAssertEqual(topics.map { $0.links.map(\.url) }, [[], ["https://a.example/bikes"]])
        }
    }

    func testWrappedHeadingJoinsAfterCapitalizedConjunctions() {
        for conjunction in ["And", "AND"] {
            let md = """
                ## Storms Close the Pier \(conjunction)
                ## Ferry Crews Rest
                https://a.example/pier
                ## Bakery Ovens
                https://b.example/ovens
                """
            let blocks = NotesMarkdown.blocks(from: md)
            XCTAssertEqual(blocks.prefix(2).map(\.kind), [.heading(2), .heading(2)])
            XCTAssertFalse(blocks[1].afterBlank)
            let topics = EpisodeNotes.parse(markdown: md).topics
            XCTAssertEqual(topics.map(\.heading), ["Storms Close the Pier \(conjunction) Ferry Crews Rest", "Bakery Ovens"])
            XCTAssertEqual(topics.map { $0.links.map(\.url) }, [["https://a.example/pier"], ["https://b.example/ovens"]])
        }
    }

    func testWrappedHeadingJoinsBeforeQuotedContinuation() {
        let md = """
            ## Volunteers restore the
            ## “Blue Star” ferry
            https://a.example/ferry
            ## Bakery ovens
            https://b.example/ovens
            """
        let blocks = NotesMarkdown.blocks(from: md)
        XCTAssertEqual(blocks.prefix(2).map(\.kind), [.heading(2), .heading(2)])
        XCTAssertFalse(blocks[1].afterBlank)
        XCTAssertEqual(blocks[1].text.first, "“")
        let topics = EpisodeNotes.parse(markdown: md).topics
        XCTAssertEqual(topics.map(\.heading), ["Volunteers restore the “Blue Star” ferry", "Bakery ovens"])
        XCTAssertEqual(topics.map { $0.links.map(\.url) }, [["https://a.example/ferry"], ["https://b.example/ovens"]])
    }

    func testAWordStartingWithADigitContinuesAHeading() {
        let md = "## The rollout of the\n## 5G network\nhttps://a.example/network\n## Ferry timetable\nhttps://b.example/ferry"
        let blocks = NotesMarkdown.blocks(from: md)
        XCTAssertEqual(blocks.prefix(2).map(\.kind), [.heading(2), .heading(2)])
        let topics = EpisodeNotes.parse(markdown: md).topics
        XCTAssertEqual(topics.map(\.heading), ["The rollout of the 5G network", "Ferry timetable"])
        XCTAssertEqual(topics.map { $0.links.map(\.url) }, [["https://a.example/network"], ["https://b.example/ferry"]])
    }

    func testNumberedAndLetteredHeadingsAreNotJoined() {
        for (first, second, headings) in [("1. Plan A", "2. Plan B", ["Plan A", "Plan B"]),
                                          ("Plan A", "Plan B", ["Plan A", "Plan B"]),
                                          ("Storms close the pier and", "2. Ferry crews rest", ["Storms close the pier and", "Ferry crews rest"]),
                                          ("Storms close the pier and", "Topic 2: Ferry crews rest", ["Storms close the pier and", "Ferry crews rest"]),
                                          // a number without punctuation; it stays in the heading
                                          ("#1 Portland, OR", "#2 Seattle, WA", ["#1 Portland, OR", "#2 Seattle, WA"]),
                                          ("1 Portland, OR", "2 Seattle", ["1 Portland, OR", "2 Seattle"]),
                                          ("No. 1 Portland, OR", "No. 2 Seattle", ["No. 1 Portland, OR", "No. 2 Seattle"]),
                                          ("Topic 1 Portland, OR", "Topic 2 Seattle", ["Topic 1 Portland, OR", "Topic 2 Seattle"]),
                                          ("(1) Portland, OR", "(2) Seattle", ["(1) Portland, OR", "(2) Seattle"]),
                                          ("[1] Portland, OR", "[2] Seattle, WA", ["[1] Portland, OR", "[2] Seattle, WA"]),
                                          ("Topic #1 Portland, OR", "Topic #2 Seattle", ["Topic #1 Portland, OR", "Topic #2 Seattle"]),
                                          ("The council passes the", "2026 budget", ["The council passes the", "2026 budget"])] {
            let md = "## \(first)\n## \(second)\nhttps://a.example/second\n## 3. Ferry timetable\nhttps://b.example/ferry"
            let blocks = NotesMarkdown.blocks(from: md)
            XCTAssertEqual(blocks.prefix(2).map(\.kind), [.heading(2), .heading(2)])
            XCTAssertFalse(blocks[1].afterBlank)
            let topics = EpisodeNotes.parse(markdown: md).topics
            XCTAssertEqual(topics.map(\.heading), headings + ["Ferry timetable"])
            XCTAssertEqual(topics.map { $0.links.map(\.url) }, [[], ["https://a.example/second"], ["https://b.example/ferry"]])
        }
    }

    // MARK: Rich text (docx / html / rtf through NSAttributedString)

    private func richDocument() -> NSAttributedString {
        let s = NSMutableAttributedString()
        func para(_ text: String, size: CGFloat, bold: Bool = false, link: (String, URL)? = nil) {
            let font = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
            s.append(NSAttributedString(string: text, attributes: [.font: font]))
            if let (t, u) = link { s.append(NSAttributedString(string: t, attributes: [.font: font, .link: u])) }
            s.append(NSAttributedString(string: "\n", attributes: [.font: font]))
        }
        para("Example Show Notes", size: 24, bold: true)
        para("Lighthouse keepers adopt solar lamps", size: 16, bold: true)
        para("Coastal lamps switch to panels. Chapter link: ", size: 11, link: ("Lamp story", URL(string: "https://news.example.org/lamps")!))
        para("Bakery ovens reach the cloud", size: 16, bold: true)
        para("Ovens with accounts. ", size: 11, link: ("Oven piece", URL(string: "https://www.google.com/url?q=https%3A%2F%2Fovens.example.net%2Fa&sa=D")!))
        para("More ovens text with a bare link https://ovens.example.net/b", size: 11)
        return s
    }

    private func check(_ n: EpisodeNotes, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(n.topics.map(\.heading), ["Lighthouse keepers adopt solar lamps", "Bakery ovens reach the cloud"], file: file, line: line)
        XCTAssertEqual(n.topics.first?.links.first?.url, "https://news.example.org/lamps", file: file, line: line)
        XCTAssertEqual(n.topics.first?.links.first?.text, "Lamp story", file: file, line: line)
        XCTAssertEqual(n.topics.last?.links.map(\.url), ["https://ovens.example.net/a", "https://ovens.example.net/b"], file: file, line: line)
    }

    private func tempFile(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString).\(ext)")
    }

    private func loadAsGoogleDoc(_ data: Data) throws -> EpisodeNotes {
        let url = tempFile("gdoc")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)
        let notes = try EpisodeNotes.load(url)
        XCTAssertEqual(notes.fileName, url.lastPathComponent)
        XCTAssertEqual(notes.sha256, EpisodeNotes.sha256(data))
        return notes
    }

    func testRTFRoundTrip() throws {
        let doc = richDocument()
        let data = try doc.data(from: NSRange(location: 0, length: doc.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        let url = tempFile("rtf")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let n = try EpisodeNotes.load(url)
        check(n)
        XCTAssertEqual(n.sourceFormat, .rtf)
        XCTAssertEqual(n.sha256, EpisodeNotes.sha256(data))
        XCTAssertEqual(try Data(contentsOf: url), data, "the notes file is never changed")
        let disguised = try loadAsGoogleDoc(data)
        XCTAssertEqual(disguised.sourceFormat, .rtf)
        check(disguised)
    }

    /// `w:numId 0` means "no numbering" in Word; such a paragraph is plain text, not a list item.
    func testDocxNumIdZeroIsNotAListItem() {
        func p(_ num: Int, _ t: String) -> String {
            "<w:p><w:pPr><w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"\(num)\"/></w:numPr></w:pPr><w:r><w:t>\(t)</w:t></w:r></w:p>"
        }
        let numIdFirst = "<w:p><w:pPr><w:numPr><w:numId w:val=\"0\"/><w:ilvl w:val=\"1\"/></w:numPr></w:pPr><w:r><w:t>plain2</w:t></w:r></w:p>"
        let xml = "<w:document xmlns:w=\"w\"><w:body>\(p(1, "listed"))\(p(0, "plain"))\(numIdFirst)</w:body></w:document>"
        let parser = NotesDocx.DocumentParser(rels: [:], styles: [:])
        let x = XMLParser(data: Data(xml.utf8))
        x.delegate = parser
        XCTAssertTrue(x.parse())
        XCTAssertEqual(parser.blocks.count, 3)
        if case .listItem = parser.blocks[0].kind {} else { XCTFail("numId 1 should be a list item") }
        if case .paragraph = parser.blocks[1].kind {} else { XCTFail("numId 0 should be a paragraph") }
        if case .paragraph = parser.blocks[2].kind {} else { XCTFail("numId 0 before ilvl should be a paragraph") }
    }

    /// A header that declares a huge (or ZIP64) uncompressed size is rejected without allocating it.
    func testDocxWithOversizedEntryIsRejected() throws {
        let doc = "<?xml version=\"1.0\"?><w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:body><w:p><w:r><w:t>hi</w:t></w:r></w:p></w:body></w:document>"
        let url = tempFile("docx")
        try TestZip.write(["word/document.xml": Data(doc.utf8)], to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        var bytes = [UInt8](try Data(contentsOf: url))
        XCTAssertNotNil(NotesDocx.blocks(from: Data(bytes)), "the untouched archive reads")
        let cd = try XCTUnwrap((0..<(bytes.count - 4)).first { bytes[$0] == 0x50 && bytes[$0 + 1] == 0x4B && bytes[$0 + 2] == 0x01 && bytes[$0 + 3] == 0x02 })
        for k in 24..<28 { bytes[cd + k] = 0xFF }   // uncompressed size = 0xFFFFFFFF
        XCTAssertNil(NotesDocx.blocks(from: Data(bytes)))
        for k in 24..<28 { bytes[cd + k] = 0 }
        bytes[cd + 27] = 0x7F                        // ~2 GB: over the cap
        XCTAssertNil(NotesDocx.blocks(from: Data(bytes)))
        // A smaller declared size than the real content must not be accepted as (truncated) XML.
        for k in 24..<28 { bytes[cd + k] = 0 }
        bytes[cd + 24] = 10
        XCTAssertNil(NotesDocx.blocks(from: Data(bytes)))
    }

    /// A .docx shaped like a Google Docs download: Title, Heading2 groups, Heading3 topics,
    /// w:hyperlink runs (through relationships, one Google redirect), a HYPERLINK field,
    /// numbered paragraphs, a bold run.
    func testDocxHeadingStylesAndHyperlinks() throws {
        func p(_ style: String?, _ runs: String, num: Bool = false) -> String {
            var ppr = ""
            if let style { ppr += "<w:pStyle w:val=\"\(style)\"/>" }
            if num { ppr += "<w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"1\"/></w:numPr>" }
            return "<w:p><w:pPr>\(ppr)</w:pPr>\(runs)</w:p>"
        }
        func r(_ t: String, bold: Bool = false) -> String { "<w:r>\(bold ? "<w:rPr><w:b/></w:rPr>" : "")<w:t xml:space=\"preserve\">\(t)</w:t></w:r>" }
        func h(_ id: String, _ t: String) -> String { "<w:hyperlink r:id=\"\(id)\">\(r(t))</w:hyperlink>" }
        let body = [
            p("Title", r("Example Show Notes")),
            p(nil, r("Date: ", bold: true) + r("some day")),
            p("Heading2", r("Group One")),
            p("Heading3", r("Lighthouse keepers adopt solar lamps")),
            p(nil, r("Coastal lamps switch to panels."), num: true),
            p(nil, r("Chapter link: ") + h("rId10", "Lamp story"), num: true),
            p(nil, r("Primary: ") + h("rId11", "Lamp source"), num: true),
            p("Heading3", r("Bakery ovens reach the cloud")),
            p(nil, r("Ovens with accounts. ") + h("rId12", "Oven piece")),
            p(nil, "<w:r><w:fldChar w:fldCharType=\"begin\"/></w:r><w:r><w:instrText> HYPERLINK \"https://ovens.example.net/b\" </w:instrText></w:r><w:r><w:fldChar w:fldCharType=\"separate\"/></w:r>" + r("second oven piece") + "<w:r><w:fldChar w:fldCharType=\"end\"/></w:r>"),
            p("Heading2", r("Group Two")),
            p("Heading3", r("Penguins learn to type")),
            p(nil, r("Read ") + h("rId13", "the penguin post")),
        ].joined()
        let document = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><w:body>\(body)</w:body></w:document>"
        func rel(_ id: String, _ url: String) -> String {
            "<Relationship Id=\"\(id)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink\" Target=\"\(url)\" TargetMode=\"External\"/>"
        }
        let rels = "<?xml version=\"1.0\"?><Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
            + rel("rId10", "https://news.example.org/lamps") + rel("rId11", "https://example.com/lamps/primary")
            + rel("rId12", "https://www.google.com/url?q=https://ovens.example.net/a&amp;sa=D") + rel("rId13", "https://penguins.example/post")
            + "</Relationships>"
        let url = tempFile("docx")
        try TestZip.write(["word/document.xml": Data(document.utf8), "word/_rels/document.xml.rels": Data(rels.utf8)], to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let before = try Data(contentsOf: url)
        let n = try EpisodeNotes.load(url)
        XCTAssertEqual(n.sourceFormat, .docx)
        XCTAssertEqual(n.topics.map(\.heading), ["Lighthouse keepers adopt solar lamps", "Bakery ovens reach the cloud", "Penguins learn to type"])
        XCTAssertEqual(n.topics[0].links.map(\.url), ["https://news.example.org/lamps", "https://example.com/lamps/primary"])
        XCTAssertEqual(n.topics[0].links[0].text, "Lamp story")
        XCTAssertEqual(n.topics[1].links.map(\.url), ["https://ovens.example.net/a", "https://ovens.example.net/b"])
        XCTAssertEqual(n.topics[1].links[1].text, "second oven piece")
        XCTAssertEqual(n.topics[2].links.first?.text, "the penguin post")
        XCTAssertEqual(try Data(contentsOf: url), before, "the notes file is never changed")
        let disguised = try loadAsGoogleDoc(before)
        XCTAssertEqual(disguised.sourceFormat, .docx)
        XCTAssertEqual(disguised.topics.map { $0.heading }, n.topics.map { $0.heading })
        XCTAssertEqual(disguised.topics.map { $0.links }, n.topics.map { $0.links })
    }

    func testHTMLWithHeadingsAndClassBold() throws {
        let html = """
            <html><head><meta charset="utf-8"><style>.c1{font-weight:700}</style></head><body>
            <p class="title">Example Show Notes</p>
            <h2>Lighthouse keepers adopt solar lamps</h2>
            <p>Coastal lamps switch to panels. Chapter link: <a href="https://news.example.org/lamps">Lamp story</a></p>
            <h2><span class="c1">Bakery ovens reach the cloud</span></h2>
            <ul><li>Ovens with accounts. <a href="https://www.google.com/url?q=https://ovens.example.net/a&amp;sa=D">Oven piece</a></li>
            <li>More ovens text with a bare link https://ovens.example.net/b</li></ul>
            </body></html>
            """
        let url = tempFile("html")
        try html.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        check(try EpisodeNotes.load(url))
        let disguised = try loadAsGoogleDoc(Data("\u{FEFF} \n<!-- exported --> <!DOCTYPE html>\n\(html)".utf8))
        XCTAssertEqual(disguised.sourceFormat, .html)
        check(disguised)

        for name in ["notes.md", "notes.txt"] {
            for document in [html, "<!DOCTYPE html>\n\(html)"] {
                let exported = try EpisodeNotes.load(Data(document.utf8), fileName: name)
                XCTAssertEqual(exported.sourceFormat, .html)
                check(exported)
            }
        }
    }

    func testDetectsHTMLWithLeadingWhitespaceAndComments() {
        XCTAssertTrue(EpisodeNotes.startsWithHTML(Data("\u{FEFF} \n<!--\n Exported\n --> <!DOCTYPE HTML><html>".utf8)))
        XCTAssertFalse(EpisodeNotes.startsWithHTML(Data("<https://example.org/lamps>\n## Solar lamps".utf8)))
    }

    func testMarkdownAndTextKeepMarkdownParsingAfterAnHTMLFragment() throws {
        let headings = ["Solar lamps", "Bakery ovens"]
        let links = ["https://example.org/lamps", "https://example.org/ovens"]
        let markdown = zip(headings, links).map { heading, link in
            "## \(heading)\n[Read](\(link))"
        }.joined(separator: "\n\n")
        let data = Data("<div>Episode notes</div>\n\n\(markdown)".utf8)
        XCTAssertTrue(EpisodeNotes.startsWithHTML(data))

        let names: [(String, EpisodeNotes.Format)] = [("notes.md", .markdown), ("notes.txt", .text)]
        for (name, format) in names {
            let notes = try EpisodeNotes.load(data, fileName: name)
            XCTAssertEqual(notes.sourceFormat, format)
            XCTAssertEqual(notes.topics.map { $0.heading }, headings)
            XCTAssertEqual(notes.topics.compactMap { $0.links.first?.url }, links)
        }
    }

    func testMarkdownAndTextFallBackToHTMLWhenFragmentHasNoMarkdownTopics() throws {
        let html = """
            <h2>Solar lamps</h2>
            <p>Coastal lamps are switching to solar panels. <a href="https://example.org/lamps">Read the article</a></p>
            """
        let data = Data(html.utf8)
        XCTAssertTrue(EpisodeNotes.startsWithHTML(data))
        XCTAssertTrue(EpisodeNotes.parse(markdown: html).topics.isEmpty)

        for name in ["notes.md", "notes.txt"] {
            let notes = try EpisodeNotes.load(data, fileName: name)
            XCTAssertEqual(notes.sourceFormat, .html)
            XCTAssertEqual(notes.topics.map { $0.heading }, ["Solar lamps"])
            XCTAssertEqual(notes.topics.flatMap { $0.links }, [.init(url: "https://example.org/lamps", text: "Read the article")])
        }
    }

    func testPDFWithMisleadingExtensionReadsTextFromEveryPage() throws {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data as CFMutableData))
        var bounds = CGRect(x: 0, y: 0, width: 400, height: 400)
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        let headings = ["Lighthouse lamps", "Bakery ovens"]
        let links = ["https://example.org/lamps", "https://example.org/ovens"]
        for (heading, link) in zip(headings, links) {
            context.beginPDFPage(nil)
            for (text, y) in [(heading, 350.0), (link, 325.0)] {
                let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
                let line = CTLineCreateWithAttributedString(NSAttributedString(
                    string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
                ))
                context.textPosition = CGPoint(x: 30, y: y)
                CTLineDraw(line, context)
            }
            context.endPDFPage()
        }
        context.closePDF()
        let bytes = data as Data
        XCTAssertTrue(bytes.starts(with: "%PDF".utf8))
        let pdf = try XCTUnwrap(PDFDocument(data: bytes))
        let text = (0..<pdf.pageCount).compactMap { pdf.page(at: $0)?.string }.joined(separator: "\n\n")
        let plain = EpisodeNotes.parse(markdown: text)
        XCTAssertEqual(plain.topics.map { $0.heading }, headings)
        for name in ["notes.gdoc", "notes.docx"] {
            let notes = try EpisodeNotes.load(bytes, fileName: name)
            XCTAssertEqual(notes.sourceFormat, .text)
            XCTAssertEqual(notes.topics.map { $0.heading }, headings)
            XCTAssertEqual(notes.topics.compactMap { $0.links.first?.url }, links)
            XCTAssertEqual(notes.topics.map { $0.body }, plain.topics.map { $0.body })
            XCTAssertEqual(notes.topics.map { $0.links }, plain.topics.map { $0.links })
        }
    }

    func testPDFHeadingAndAnnotationRetainTheLinkedText() throws {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data as CFMutableData))
        var bounds = CGRect(x: 0, y: 0, width: 400, height: 400)
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        let address = try XCTUnwrap(URL(string: "https://example.org/lamps"))
        let heading = "Lighthouse lamps"
        let linkedLine = "Read the article for more."
        context.beginPDFPage(nil)
        for (text, size, y) in [(heading, 24.0, 350.0),
                                ("Coastal lamps switch to solar panels.", 12.0, 320.0),
                                (linkedLine, 12.0, 295.0)] {
            let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
            ))
            context.textPosition = CGPoint(x: 30, y: y)
            CTLineDraw(line, context)
            if text == linkedLine {
                let start = CTLineGetOffsetForStringIndex(line, 5, nil)
                let end = CTLineGetOffsetForStringIndex(line, 16, nil)
                context.setURL(address as CFURL, for: CGRect(x: 30 + start, y: y - 3, width: end - start, height: 15))
            }
        }
        context.endPDFPage()
        context.closePDF()
        let bytes = data as Data
        let pdf = try XCTUnwrap(PDFDocument(data: bytes))
        let page = try XCTUnwrap(pdf.page(at: 0))
        let text = try XCTUnwrap(page.string)
        XCTAssertTrue(text.contains(heading))
        XCTAssertTrue(text.contains(linkedLine))
        XCTAssertTrue(EpisodeNotes.parse(markdown: text).topics.isEmpty)
        let attributed = try XCTUnwrap(page.attributedString)
        let headingRange = NSRange(try XCTUnwrap(attributed.string.range(of: heading)), in: attributed.string)
        let bodyRange = NSRange(try XCTUnwrap(attributed.string.range(of: linkedLine)), in: attributed.string)
        let headingSize = try XCTUnwrap(NotesRichText.pointSize(attributed.attribute(.font, at: headingRange.location, effectiveRange: nil)))
        let bodySize = try XCTUnwrap(NotesRichText.pointSize(attributed.attribute(.font, at: bodyRange.location, effectiveRange: nil)))
        XCTAssertTrue(headingSize > bodySize)
        let annotation = try XCTUnwrap(page.annotations.first { $0.url == address })
        XCTAssertEqual(page.selection(for: annotation.bounds)?.string?.trimmingCharacters(in: .whitespacesAndNewlines), "the article")
        let notes = try EpisodeNotes.load(bytes, fileName: "notes.gdoc")
        XCTAssertEqual(notes.sourceFormat, .text)
        XCTAssertEqual(notes.topics.map { $0.heading }, [heading])
        XCTAssertEqual(notes.topics.flatMap { $0.links }, [.init(url: address.absoluteString, text: "the article")])
    }

    func testGoogleDocsLinkIDsAndResourceKeys() throws {
        let examples: [(String, String, String?)] = [
            (#"{"doc_id":"Direct_01","resource_id":"document:Other","resourcekey":"key-01"}"#, "Direct_01", "key-01"),
            (#"{"doc_id":"Notes_01","resource_key":"key-01"}"#, "Notes_01", "key-01"),
            (#"{"resource_id":"document:Resource-02"}"#, "Resource-02", nil),
            (#"{"resource_id":"Resource_03"}"#, "Resource_03", nil),
            (#"{"url":"https://docs.google.com/document/d/From-url_04/edit?usp=sharing&resourcekey=key_04"}"#, "From-url_04", "key_04"),
        ]
        for (json, id, key) in examples {
            XCTAssertThrowsError(try loadAsGoogleDoc(Data(json.utf8))) { error in
                guard case EpisodeNotes.LoadError.googleDoc(let link) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(link.id, id)
                XCTAssertEqual(link.resourceKey, key)
                XCTAssertEqual(link.exportURL.absoluteString,
                               "https://docs.google.com/document/d/\(id)/export?format=md" + (key.map { "&resourcekey=\($0)" } ?? ""))
            }
        }
        for name in ["notes", "notes.download", "notes.txt"] {
            XCTAssertThrowsError(try EpisodeNotes.load(Data(#"{"doc_id":"UnknownExtension"}"#.utf8), fileName: name)) { error in
                guard case EpisodeNotes.LoadError.googleDoc(let link) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(link.id, "UnknownExtension")
            }
        }
    }

    func testGoogleDocsLinkIgnoresEmptyResourceKeys() throws {
        let examples: [(String, String?)] = [
            (#"{"doc_id":"Notes_01","resource_key":""}"#, nil),
            (#"{"doc_id":"Notes_01","resourcekey":""}"#, nil),
            (#"{"url":"https://docs.google.com/document/d/Notes_01/edit?resourcekey="}"#, nil),
            (#"{"url":"https://docs.google.com/document/d/Notes_01/edit?resourcekey=url_key","resource_key":"","resourcekey":""}"#, "url_key"),
            (#"{"url":"https://docs.google.com/document/d/Notes_01/edit?resourcekey=","resource_key":"field_key","resourcekey":""}"#, "field_key"),
            (#"{"url":"https://docs.google.com/document/d/Notes_01/edit?resourcekey=&resourcekey=url_key"}"#, "url_key"),
        ]
        for (json, key) in examples {
            let data = Data(json.utf8)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
            let query = fields["url"].flatMap { URLComponents(string: $0)?.queryItems } ?? []
            XCTAssertTrue(fields["resource_key"] == "" || fields["resourcekey"] == ""
                          || query.contains { $0.name == "resourcekey" && $0.value == "" })

            XCTAssertThrowsError(try loadAsGoogleDoc(data)) { error in
                guard case EpisodeNotes.LoadError.googleDoc(let link) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(link.id, "Notes_01")
                XCTAssertEqual(link.resourceKey, key)
                XCTAssertEqual(link.exportURL.absoluteString,
                               "https://docs.google.com/document/d/Notes_01/export?format=md" + (key.map { "&resourcekey=\($0)" } ?? ""))
            }
        }
    }

    func testGoogleDocsLinkIgnoresValuelessResourceKeys() throws {
        let examples: [(String, String?)] = [
            ("resourcekey", nil),
            ("resourcekey&resourcekey=&resourcekey=url_key", "url_key"),
        ]
        for (query, key) in examples {
            let address = "https://docs.google.com/document/d/Notes_01/edit?\(query)"
            let components = try XCTUnwrap(URLComponents(string: address))
            XCTAssertTrue(components.queryItems?.contains { $0.name == "resourcekey" && $0.value == nil } == true)
            let data = try JSONSerialization.data(withJSONObject: ["url": address])

            XCTAssertThrowsError(try loadAsGoogleDoc(data)) { error in
                guard case EpisodeNotes.LoadError.googleDoc(let link) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(link.id, "Notes_01")
                XCTAssertEqual(link.resourceKey, key)
                XCTAssertEqual(link.exportURL.absoluteString,
                               "https://docs.google.com/document/d/Notes_01/export?format=md" + (key.map { "&resourcekey=\($0)" } ?? ""))
            }
        }
    }

    func testGoogleDocsLinkRejectsInvalidIDsAddressesAndKeys() throws {
        for json in [
            #"{"doc_id":"id/extra","resource_id":"document:Valid"}"#,
            #"{"resource_id":"document:bad%2Fid"}"#,
            #"{"url":"https://docs.google.com.example.org/document/d/Valid/edit"}"#,
            #"{"url":"https://docs.google.com@foreign.example/document/d/Valid/edit"}"#,
            #"{"doc_id":"Valid","resourcekey":"key&extra=1"}"#,
            #"{"doc_id":"Valid","resource_key":"key&extra=1"}"#,
            #"{"url":"https://docs.google.com/document/d/Valid/edit?resourcekey=bad%26key","resource_key":""}"#,
        ] {
            XCTAssertThrowsError(try loadAsGoogleDoc(Data(json.utf8))) { error in
                guard case EpisodeNotes.LoadError.invalidGoogleDoc = error else { return XCTFail("\(error)") }
            }
        }
    }

    func testUnknownAndGoogleDocsExtensionsFallBackToUTF8Text() throws {
        let data = Data("## Solar lamps\nhttps://example.org/lamps".utf8)
        let examples: [(String, EpisodeNotes.Format)] = [("notes", .text), ("notes.download", .text),
                                                        ("notes.gdoc", .text), ("notes.txt", .text), ("notes.md", .markdown)]
        for (name, format) in examples {
            let notes = try EpisodeNotes.load(data, fileName: name)
            XCTAssertEqual(notes.sourceFormat, format)
            XCTAssertEqual(notes.topics.first?.heading, "Solar lamps")
            XCTAssertEqual(notes.topics.first?.links.first?.url, "https://example.org/lamps")
        }
        let plainText = "Solar lamps\nhttps://example.org/lamps\nBakery ovens\nhttps://example.org/ovens"
        let plain = try EpisodeNotes.load(Data(plainText.utf8), fileName: "notes.gdoc")
        XCTAssertEqual(plain.sourceFormat, .text)
        XCTAssertEqual(plain.topics.map { $0.heading }, ["Solar lamps", "Bakery ovens"])
        for (bytes, name) in [(data + Data([0]), "notes.gdoc"), (data + Data([0]), "notes.download"),
                              (data + Data([0xff]), "notes.download")] {
            XCTAssertThrowsError(try EpisodeNotes.load(bytes, fileName: name)) { error in
                guard case EpisodeNotes.LoadError.unsupported = error else { return XCTFail("\(error)") }
            }
        }
    }

    func testRejectedFilesReportExtensionSizeAndContentKindWithoutNotesText() throws {
        let secret = "Private notes marker"
        let binary = Data(repeating: 0, count: 17_000) + Data(secret.utf8)
        let url = tempFile("gdoc")
        try TestZip.write(["notes.txt": Data(secret.utf8)], to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let zip = try Data(contentsOf: url)
        XCTAssertTrue(zip.starts(with: [0x50, 0x4b, 0x03, 0x04]))
        XCTAssertNil(NotesDocx.blocks(from: zip))

        for (data, kind) in [(binary, "binary data"), (zip, "ZIP archive"),
                             (Data("{\"doc_id\":\"\(secret)".utf8), "malformed Google Docs link metadata"),
                             (Data("%PDF \(secret)".utf8), "PDF")] {
            XCTAssertThrowsError(try EpisodeNotes.load(data, fileName: "notes.gdoc")) { error in
                let message = error.localizedDescription
                XCTAssertTrue(message.contains("(.gdoc, \(data.count) bytes, \(kind))"), message)
                XCTAssertFalse(message.contains(secret))
            }
        }
    }

    func testGoogleDocsFilesWithoutTopicsReportFileDetails() {
        let secret = "Private notes marker"
        for content in ["", "[]", secret] {
            XCTAssertTrue(EpisodeNotes.parse(markdown: content).topics.isEmpty)
            let data = Data(content.utf8)
            XCTAssertThrowsError(try loadAsGoogleDoc(data)) { error in
                guard case EpisodeNotes.LoadError.empty = error else { return XCTFail("\(error)") }
                let message = error.localizedDescription
                XCTAssertTrue(message.contains("(.gdoc, \(data.count) bytes, text)"), message)
                XCTAssertTrue(message.contains("headings, bold lines or numbered items, with their links"), message)
                if !content.isEmpty { XCTAssertFalse(message.contains(content), message) }
            }
        }
    }

    func testFilesWithoutTopicsReportFileDetailsForUnknownAndMissingExtensions() {
        let content = "A paragraph without topics."
        let data = Data(content.utf8)
        XCTAssertTrue(EpisodeNotes.parse(markdown: content).topics.isEmpty)

        let examples = [
            ("notes.download", "notes.download (.download, \(data.count) bytes, text)"),
            ("notes", "notes (no extension, \(data.count) bytes, text)"),
            ("notes.txt", "notes.txt"),
        ]
        for (name, details) in examples {
            XCTAssertThrowsError(try EpisodeNotes.load(data, fileName: name)) { error in
                guard case EpisodeNotes.LoadError.empty(let description) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(description, details)
            }
        }
    }

    func testOversizedFileIsRejectedBeforeOpeningIt() throws {
        let url = tempFile("gdoc")
        try Data("## Solar lamps".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: 50_000_001)
        try file.close()
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        XCTAssertEqual(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, 50_000_001)
        XCTAssertThrowsError(try FileHandle(forReadingFrom: url).close())

        XCTAssertThrowsError(try EpisodeNotes.load(url)) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("(.gdoc, 50000001 bytes, unknown content)"), message)
            XCTAssertTrue(message.contains("50 MB"), message)
        }
    }

    /// The shared paragraph logic that the AppKit and UIKit importers both use: headings from
    /// larger type (UIKit has no heading levels), bold from the font's traits, link runs.
    func testRichTextSharedLogicFromFontsAlone() throws {
        let blocks = NotesRichText.blocks(from: richDocument())
        XCTAssertEqual(blocks.map(\.text).first, "Example Show Notes")
        guard case .heading(1) = blocks[0].kind, case .heading(2) = blocks[1].kind else { return XCTFail("\(blocks.map(\.kind))") }
        XCTAssertTrue(blocks[1].bold)
        XCTAssertFalse(blocks[2].bold)
        XCTAssertEqual(blocks[2].links.map(\.url), ["https://news.example.org/lamps"])
        XCTAssertEqual(NotesRichText.pointSize(NSFont.systemFont(ofSize: 17)), 17)
        XCTAssertNil(NotesRichText.pointSize("not a font"))
        XCTAssertTrue(NotesRichText.isBold(NSFont.boldSystemFont(ofSize: 12)))
        XCTAssertFalse(NotesRichText.isBold(NSFont.systemFont(ofSize: 12)))
        XCTAssertEqual(NotesRichText.headerLevel(nil), 0)
        // the Mac imports every rich format; iOS reads .docx directly and has no .doc importer
        XCTAssertEqual(NotesRichText.documentType(for: .html), .html)
        XCTAssertEqual(NotesRichText.documentType(for: .rtf), .rtf)
        XCTAssertEqual(NotesRichText.documentType(for: .docx), .officeOpenXML)
        XCTAssertEqual(NotesRichText.documentType(for: .doc), .docFormat)
    }

    func testUnsupportedAndEmpty() throws {
        XCTAssertThrowsError(try EpisodeNotes.load(URL(fileURLWithPath: "/tmp/notes.pdf")))
        let url = tempFile("md")
        try "nothing here".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try EpisodeNotes.load(url))
    }

    // MARK: Saved with the edit

    func testReviewLogKeepsNotesAndChapterTopicFields() throws {
        var p = EditPlan(sources: [SourceInfo(path: "a", sha256: "", sampleRate: 1000, frames: 10_000),
                                   SourceInfo(path: "b", sha256: "", sampleRate: 1000, frames: 10_000)],
                         settings: AutoEditSettings(), totalFrames: 10_000)
        var notes = EpisodeNotes.parse(markdown: cardsMarkdown, fileName: "n.md", sha256: "abc")
        notes.attached = Date(timeIntervalSince1970: 1_800_000_000)
        notes.articleTitles = ["https://news.example.org/lamps-story": "Lamps Go Solar"]
        var m = p.placing(ChapterMark(anchorFrame: 0, status: .accepted), atOutput: 4000)
        m.url = "https://news.example.org/lamps-story"; m.topicID = notes.topics[0].id; m.topicSource = "user"
        m.matchedTopicID = notes.topics[1].id; m.matchConfidence = 0.4; m.titleSource = "topic"; m.titleOption = notes.topics[0].heading
        m.title = notes.topics[0].heading
        p.chapters = [m]
        var log = ReviewLog(plan: p, app: "test", exported: false)
        log.attach(notes)
        let url = tempFile("json")
        try log.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let back = try ReviewLog.read(url)
        XCTAssertEqual(back.notes, notes)
        XCTAssertEqual(back.chapters?.first?.topicHeading, notes.topics[0].heading)
        XCTAssertEqual(back.restoredChapters(), [m])
        XCTAssertEqual(p.chapterCues().last?.url, "https://news.example.org/lamps-story")

        // files written before notes still read
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        json["notes"] = nil
        var chapters = json["chapters"] as! [[String: Any]]
        for k in ["url", "urlEdited", "topicID", "topicHeading", "topicSource", "matchedTopicID", "matchConfidence", "titleSource", "titleOption"] {
            chapters[0][k] = nil
        }
        json["chapters"] = chapters
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        let old = try ReviewLog.read(url)
        XCTAssertNil(old.notes)
        XCTAssertNil(old.restoredChapters().first?.url)
    }

    func testChapterSidecarMatchesStartsWithin50ms() throws {
        let side = ChapterSidecar(cues: [ChapterCue(frame: 0, title: "Intro"), ChapterCue(frame: 12_000, title: "Lamps", url: "https://a.example/one")],
                                  sampleRate: 1000)
        let mix = tempFile("wav")
        let url = ChapterSidecar.url(forMix: mix)
        XCTAssertEqual(url.lastPathComponent, mix.deletingPathExtension().lastPathComponent + ".chapters.json")
        try side.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let back = try ChapterSidecar.read(url)
        XCTAssertEqual(back.url(near: 12.04), "https://a.example/one")
        XCTAssertNil(back.url(near: 12.08))
        XCTAssertNil(back.url(near: 0))
        XCTAssertNil(back.notes, "no notes: older readers see the same file")
    }

    func testChapterArtTravelsFromMarkToCueToSidecar() throws {
        var p = EditPlan(sources: [SourceInfo(path: "a", sha256: "", sampleRate: 1000, frames: 100_000),
                                   SourceInfo(path: "b", sha256: "", sampleRate: 1000, frames: 100_000)],
                         settings: AutoEditSettings(), totalFrames: 100_000)
        var m = ChapterMark(anchorFrame: 12_000, title: "Lamps", status: .accepted)
        m.artPath = "/tmp/art/lamps.jpg"; m.artSource = "primary"
        p.chapters = [m, ChapterMark(anchorFrame: 30_000, title: "Bees", status: .accepted)]
        let cues = p.chapterCues()
        XCTAssertEqual(cues.map(\.image), [nil, "/tmp/art/lamps.jpg", nil])
        let side = ChapterSidecar(plan: p, cues: cues, notes: nil)
        let url = tempFile("json")
        defer { try? FileManager.default.removeItem(at: url) }
        try side.write(to: url)
        XCTAssertEqual(try ChapterSidecar.read(url).entry(near: 12)?.image, "/tmp/art/lamps.jpg")
        // older marks and sidecars decode without art
        let old = try JSONDecoder().decode(ChapterSidecar.Entry.self, from: Data(#"{"start":1,"title":"A"}"#.utf8))
        XCTAssertNil(old.image)
    }

    func testChapterSidecarCarriesNotesAndTopicsAndReadsOldFiles() throws {
        let notes = EpisodeNotes.parse(markdown: "## Lamps\nSolar.\n\n## Ovens\nCloud.", fileName: "n.md", sha256: "abc")
        let side0 = ChapterSidecar(cues: [ChapterCue(frame: 0, title: "Intro"), ChapterCue(frame: 12_000, title: "Lamps")], sampleRate: 1000)
        var side = side0
        side.notes = notes
        side.chapters[1].topicID = notes.topics[0].id
        let mix = tempFile("wav")
        let url = ChapterSidecar.url(forMix: mix)
        defer { try? FileManager.default.removeItem(at: url) }
        try side.write(to: url)
        let back = try ChapterSidecar.read(url)
        XCTAssertEqual(back.notes?.topics.map(\.heading), ["Lamps", "Ovens"])
        XCTAssertEqual(back.entry(near: 12.01)?.topicID, notes.topics[0].id)
        XCTAssertNil(back.entry(near: 0)?.topicID)
        XCTAssertEqual(ChapterSidecar.transcriptURL(forMix: mix).lastPathComponent,
                       mix.deletingPathExtension().lastPathComponent + ".transcript.json")
        // a file from before notes and topics
        try Data(#"{"format":"autoedit-chapters","formatVersion":1,"chapters":[{"start":1.5,"title":"A","url":"https://x.example"}]}"#.utf8)
            .write(to: url)
        let old = try ChapterSidecar.read(url)
        XCTAssertNil(old.notes)
        XCTAssertNil(old.chapters[0].topicID)
        XCTAssertEqual(old.url(near: 1.5), "https://x.example")
    }
}

/// Writes a stored (uncompressed) ZIP, enough for a synthetic .docx.
enum TestZip {
    static func crc32(_ d: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in d {
            c ^= UInt32(b)
            for _ in 0..<8 { c = (c >> 1) ^ (0xEDB8_8320 & (0 &- (c & 1))) }
        }
        return ~c
    }
    static func write(_ files: [String: Data], to url: URL) throws {
        func le16(_ v: Int) -> Data { withUnsafeBytes(of: UInt16(v).littleEndian) { Data($0) } }
        func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        var out = Data(), central = Data()
        for (name, data) in files.sorted(by: { $0.key < $1.key }) {
            let n = Data(name.utf8), crc = crc32(data), offset = UInt32(out.count), size = UInt32(data.count)
            let common: [Data] = [le16(0), le16(0), le16(0), le16(0), le32(crc), le32(size), le32(size), le16(n.count), le16(0)]
            out.append(le32(0x04034b50)); out.append(le16(20))
            for c in common { out.append(c) }
            out.append(n); out.append(data)
            central.append(le32(0x02014b50)); central.append(le16(20)); central.append(le16(20))
            for c in common { central.append(c) }
            for c in [le16(0), le16(0), le16(0), le32(0), le32(offset)] { central.append(c) }
            central.append(n)
        }
        let cdOffset = UInt32(out.count)
        out += central
        for c in [le32(0x06054b50), le16(0), le16(0), le16(files.count), le16(files.count), le32(UInt32(central.count)), le32(cdOffset), le16(0)] {
            out.append(c)
        }
        try out.write(to: url)
    }
}
