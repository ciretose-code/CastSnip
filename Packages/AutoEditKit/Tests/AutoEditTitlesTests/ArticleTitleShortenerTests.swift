import Testing
@testable import AutoEditTitles

/// Synthetic headlines only (no network).
struct ArticleTitleShortenerTests {
    typealias S = ArticleTitleShortener

    @Test(.timeLimit(.minutes(1))) func hostsExample() async {
        #expect(S.clean("1Password Backend Security Incident (Nov 25, 2026)") == "1Password Backend Security Incident")
        #expect(S.shortenByRules("1Password Backend Security Incident (Nov 25, 2026)") == "1Password Security Incident")
        let r = await S.shorten(title: "1Password Backend Security Incident (Nov 25, 2026)", useModel: false)
        #expect(r == .init(text: "1Password Security Incident", full: "1Password Backend Security Incident", source: .rule))
    }

    @Test(arguments: [
        ("Okta Breach (Nov 25, 2026)", "Okta Breach"),
        ("Okta Breach – November 25, 2026", "Okta Breach"),
        ("Okta Breach - Nov. 25th, 2026", "Okta Breach"),
        ("Okta Breach 2026-11-25", "Okta Breach"),
        ("2026-11-25: Okta Breach", "Okta Breach"),
        ("[Updated 11/25] Okta Breach", "Okta Breach"),
        ("Okta Breach [Updated 11/25/2026]", "Okta Breach"),
        ("Updated: Okta Breach", "Okta Breach"),
        ("Okta Breach (Updated)", "Okta Breach"),
        ("Okta Breach, updated November 25", "Okta Breach"),
        ("Okta Breach (2026)", "Okta Breach"),
        ("Monday, November 25, 2026 - Okta Breach", "Okta Breach"),
        ("Patch Tuesday, November 2026 Edition", "Patch Tuesday Edition"),
        ("Eclipse Photos for August 27-28, 2026", "Eclipse Photos"),
        ("Okta Breach 25 November 2026", "Okta Breach"),
    ])
    func datesAreRemoved(_ raw: String, _ clean: String) {
        #expect(S.clean(raw) == clean)
    }

    @Test(arguments: [
        ("BREAKING: Okta Breach Hits Customers", "Okta Breach Hits Customers"),
        ("Exclusive: Okta Breach Hits Customers", "Okta Breach Hits Customers"),
        ("EXCLUSIVE – Okta Breach Hits Customers", "Okta Breach Hits Customers"),
        ("[Video] Okta Breach Hits Customers", "Okta Breach Hits Customers"),
        ("Okta Breach Hits Customers | Example News", "Okta Breach Hits Customers"),
        ("Okta Breach Hits Customers - Example", "Okta Breach Hits Customers"),
        ("Okta Breach Hits Customers...", "Okta Breach Hits Customers"),
        ("Okta Breach Hits Customers!", "Okta Breach Hits Customers"),
        ("Okta Patches Flaws (CVE-2026-1234, CVE-2026-5678)", "Okta Patches Flaws"),
        ("Okta Patches CVE-2026-1234 and CVE-2026-5678 in Workforce", "Okta Patches in Workforce"),
        ("OpenAI is making a phone: report", "OpenAI is making a phone"),
    ])
    func prefixesSitesCVEsAndPunctuationAreRemoved(_ raw: String, _ clean: String) {
        #expect(S.clean(raw) == clean)
    }

    @Test func cleanupNeverEmptiesATitle() {
        #expect(S.clean("CVE-2026-1234") == "CVE-2026-1234")
        #expect(S.clean("A - B") == "A - B", "too short to drop a site name")
        #expect(S.clean("Nov 25, 2026") == "Nov 25, 2026")
        #expect(S.clean("May Contain Nuts") == "May Contain Nuts")
        #expect(S.clean("Mario 64 Speedrun Record") == "Mario 64 Speedrun Record")
    }

    @Test func siteMatchingTheHostIsDroppedEvenWhenLong() {
        #expect(S.clean("Eyes - NASA Science", host: "science.nasa.gov") == "Eyes")
        #expect(S.clean("Clava cairn - Wikipedia", host: "en.wikipedia.org") == "Clava cairn")
        #expect(S.clean("1Password Backend Security Incident (Nov 25, 2026) | 1Password", host: "1password.com")
                == "1Password Backend Security Incident", "a title that starts with the brand isn't a site name")
        #expect(S.clean("Clava cairn - Wikipedia") == "Clava cairn - Wikipedia", "a short title keeps an unknown suffix")
        #expect(S.clean("Krebs on Security | Patch Tuesday Notes", host: "krebsonsecurity.com") == "Patch Tuesday Notes")
    }

    @Test(.timeLimit(.minutes(1))) func shortTitlesAreUsedAsTheyAre() async {
        #expect(S.shortenByRules("Okta Breach | Example News") == "Okta Breach")
        let r = await S.shorten(title: "Okta Support Breach - Example", useModel: false)
        #expect(r.source == .asIs && r.text == "Okta Support Breach" && r.text == r.full)
    }

    @Test(arguments: [
        ("Hackers Steal Data From Major Retailer", "Hackers Steal Data"),
        ("Microsoft Patches Zero-Day Exploited in Attacks", "Microsoft Patches Zero-Day"),
        ("Operation Endgame: Police take down botnets used by ransomware gangs", "Operation Endgame"),
        ("Artemis II: NASA's First Crewed Lunar Flyby in 50 Years", "Artemis II"),
        ("Researchers Discover Critical GitHub RCE Flaw Exploitable via Git Push", "GitHub RCE Flaw"),
    ])
    func ruleShortenerKeepsAnOrderedSubsequence(_ title: String, _ short: String) {
        let out = S.ruleShorten(title)
        #expect(out == short)
        // every word comes from the title, in order
        var rest = Substring(title)
        for w in out.split(separator: " ") {
            guard let r = rest.range(of: w) else { Issue.record("\(w) not in order in \(title)"); return }
            rest = rest[r.upperBound...]
        }
        #expect(S.wordCount(out) <= S.target)
    }

    @Test func groundingAllowsInflectionsAndKeepsBrandNamesExact() {
        let title = "1Password Backend Security Incident", desc = "Attackers reached a backend system; vaults were not accessed."
        #expect(S.isGrounded("1Password Security Incident", in: [title, desc]))
        #expect(S.isGrounded("1password security incidents", in: [title, desc]) == false, "brand name case changed")
        #expect(S.isGrounded("1Password Attack", in: [title, desc]))
        #expect(S.isGrounded("1Password Vault Access", in: [title, desc]))
        #expect(S.isGrounded("1Password Data Leak", in: [title, desc]) == false)
        #expect(S.ungrounded("LastPass Security Incident", in: [title, desc]) == ["LastPass"])
        #expect(S.isGrounded("the of and", in: [title]) == false, "no content words")
    }

    @Test func modelSummariesAreTidiedAndChecked() {
        let title = "1Password Backend Security Incident", desc = "What happened."
        #expect(S.acceptSummary("\"1Password Backend Security Incident.\"", title: title, description: desc) == "1Password Security Incident")
        #expect(S.acceptSummary("1Password Breach", title: title, description: desc) == nil)
        #expect(S.acceptSummary("The Security Incident", title: title, description: desc) == "Security Incident")
    }

    @Test func pageTitleAndDescriptionFromHTML() {
        let html = #"<html><head><title>Ignored | Site</title><meta property="og:title" content="Lamps go solar &amp; bright">"#
            + #"<meta name="description" content="Keepers fit   panels &#8212; at last."></head>"#
        let page = ArticlePage(html: html)
        #expect(page.title == "Lamps go solar & bright" && page.description == "Keepers fit panels \u{2014} at last.")
        #expect(ArticlePage(html: "<title>\n Ovens  Reach the Cloud\n</title>").title == "Ovens Reach the Cloud")
        #expect(ArticlePage(html: "<p>no title</p>") == ArticlePage(title: nil, description: nil))
        #expect(ArticlePage(html: #"<meta content="Og first" property="og:description"><meta name="description" content="x">"#).description == "Og first")
    }
}
