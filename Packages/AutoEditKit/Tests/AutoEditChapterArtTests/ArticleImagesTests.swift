import Foundation
import Testing
@testable import AutoEditChapterArt

/// Synthetic HTML only (no network).
struct ArticleImagesTests {
    let page = URL(string: "https://news.example.com/2026/11/story.html")!

    func parse(_ body: String, head: String = "") -> ArticlePage {
        ArticlePage(html: "<html><head><title>Story</title>\(head)</head><body>\(body)</body></html>", url: page)
    }

    @Test(.timeLimit(.minutes(1))) func openGraphImageLeadsThenArticleImages() {
        let p = parse("""
            <header class="site-header"><img src="/static/logo.png" width="200" height="60"></header>
            <nav><img src="/img/menu-promo.jpg" width="600" height="400"></nav>
            <article><h1>Story</h1>
              <figure><img src="/img/inline-1.jpg" width="800" height="500" alt="Diagram of the attack chain"></figure>
              <p>Text</p>
              <img data-src="/img/lazy.jpg" src="data:image/gif;base64,R0lGOD" width="900" height="600">
            </article>
            <footer><img src="/img/footer.jpg" width="800" height="600"></footer>
            """, head: """
            <meta property="og:image" content="https://cdn.example.com/hero.jpg"><meta property="og:description" content="What happened.">
            """)
        #expect(p.images.first?.url.absoluteString == "https://cdn.example.com/hero.jpg")
        #expect(p.images.first?.source == .openGraph)
        let urls = p.images.map(\.url.lastPathComponent)
        #expect(urls.contains("inline-1.jpg"))
        #expect(urls.contains("lazy.jpg"))
        #expect(!urls.contains("logo.png"))
        #expect(!urls.contains("footer.jpg"))
        #expect(!urls.contains("menu-promo.jpg"))
        #expect(p.description == "What happened.")
        #expect(p.title == "Story")
    }

    @Test(.timeLimit(.minutes(1))) func rejectsIconsAvatarsPixelsAndTinyImages() {
        let p = parse("""
            <main>
              <img src="/a/avatar-jane.jpg" width="400" height="400">
              <img src="/a/photo.jpg" class="author-photo" width="400" height="400">
              <img src="https://pixel.tracker.example/p.gif">
              <img src="/a/small.jpg" width="80" height="80">
              <img src="/a/strip.jpg" width="1200" height="100">
              <img src="/a/icon-share.png" width="400" height="400">
              <img src="https://ads.doubleclick.net/x.jpg" width="728" height="300">
              <img src="/a/diagram.svg" width="800" height="600">
              <img src="/a/real.jpg" width="1200" height="800">
            </main>
            """)
        #expect(p.images.map(\.url.lastPathComponent) == ["real.jpg"])
    }

    @Test(.timeLimit(.minutes(1))) func largestSrcsetAndPictureSourcesWin() {
        let p = parse("""
            <article>
              <img src="/i/a-400.jpg" srcset="/i/a-400.jpg 400w, /i/a-1600.jpg 1600w, /i/a-800.jpg 800w" width="400" height="250">
              <picture><source srcset="/i/b-small.webp 640w, /i/b-big.webp 2000w"><img src="/i/b-fallback.jpg" width="640" height="400"></picture>
              <img src="/i/c.jpg" srcset="/i/c.jpg 1x, /i/c@2x.jpg 2x" width="500" height="300">
            </article>
            """)
        let names = p.images.map(\.url.lastPathComponent)
        #expect(names.contains("a-1600.jpg"))
        #expect(names.contains("b-big.webp"))
        #expect(names.contains("c@2x.jpg"))
        #expect(p.images.first { $0.url.lastPathComponent == "a-1600.jpg" }?.width == 1600)
    }

    @Test(.timeLimit(.minutes(1))) func srcsetParsing() {
        #expect(ArticleImageExtractor.largest(srcset: "a.jpg 300w, b.jpg 1200w")?.url == "b.jpg")
        #expect(ArticleImageExtractor.largest(srcset: "a.jpg 1x, b.jpg 3x, c.jpg 2x")?.url == "b.jpg")
        #expect(ArticleImageExtractor.largest(srcset: "https://img.example/x/w_400,h_300/a.jpg 400w, https://img.example/x/w_1600,h_1200/a.jpg 1600w")?.url
                == "https://img.example/x/w_1600,h_1200/a.jpg")
        #expect(ArticleImageExtractor.largest(srcset: "") == nil)
    }

    @Test(.timeLimit(.minutes(1))) func teaserCardsAndOffsitePromosRankBelowTheStory() {
        let p = parse("""
            <article>
              <img src="/i/story.jpg" width="1200" height="800">
              <a href="https://news.example.com/2026/11/other-story.html"><img src="/i/teaser.jpg" width="1200" height="800"></a>
              <a href="https://vendor.example.org/ebook"><img src="/i/promo.jpg" width="1200" height="800"></a>
            </article>
            <article class="card"><img src="/i/second-article.jpg" width="1200" height="800"></article>
            """)
        let names = p.images.map(\.url.lastPathComponent)
        #expect(names.first == "story.jpg")
        #expect(!names.contains("promo.jpg"))
        if let t = names.firstIndex(of: "teaser.jpg") { #expect(t > 0) }
    }

    @Test(.timeLimit(.minutes(1))) func siteWideShareCardGoesBehindArticleImages() {
        let p = parse("<article><img src=\"/i/story.jpg\" width=\"1200\" height=\"800\"></article>",
                      head: "<meta property=\"og:image\" content=\"/static/default-share.png\">")
        #expect(p.images.first?.url.lastPathComponent == "story.jpg")
        let logo = parse("<article><img src=\"/i/story.jpg\" width=\"1200\" height=\"800\"></article>",
                         head: "<meta property=\"og:image\" content=\"/i/card.jpg\"><meta property=\"og:image:alt\" content=\"Example logo\">")
        #expect(logo.images.first?.url.lastPathComponent == "story.jpg")
    }

    @Test(.timeLimit(.minutes(1))) func articleCopyReplacesBrandedShareCardWithFallback() {
        // The og:image is a re-crop of the article's photo with an overlay; same picture, different URL params.
        let p = parse("<main><figure><img src=\"https://i.cdn.example/media/abc/3659.jpg?width=620&dpr=2\" width=\"620\" height=\"496\"></figure></main>",
                      head: "<meta property=\"og:image\" content=\"https://i.cdn.example/media/abc/3659.jpg?width=1200&height=630&overlay-align=bottom\">")
        #expect(p.images.count == 1)
        #expect(p.images[0].source == .openGraph)
        #expect(p.images[0].url.query?.contains("width=620") == true)
        #expect(p.images[0].fallback?.query?.contains("overlay-align=bottom") == true)
    }

    @Test(.timeLimit(.minutes(1))) func jsonLDAndEntities() {
        let p = parse("""
            <script type="application/ld+json">{"@context":"https://schema.org","@type":"NewsArticle","image":[{"@type":"ImageObject","url":"https://cdn.example.com/ld.jpg"}]}</script>
            <p>no images</p>
            """, head: "<meta name=\"twitter:image\" content=\"https://cdn.example.com/tw.jpg?a=1&amp;b=2\">")
        let urls = p.images.map(\.url.absoluteString)
        #expect(urls.first == "https://cdn.example.com/tw.jpg?a=1&b=2")
        #expect(urls.contains("https://cdn.example.com/ld.jpg"))
    }

    @Test(.timeLimit(.minutes(1))) func scriptAndCommentContentIsIgnored() {
        let p = parse("""
            <!-- <img src="/i/commented.jpg" width="900" height="600"> -->
            <script>var s = '<img src="/i/scripted.jpg" width="900" height="600">';</script>
            <article><img src='/i/real.jpg' width=900 height=600></article>
            """)
        #expect(p.images.map(\.url.lastPathComponent) == ["real.jpg"])
    }

    @Test(.timeLimit(.minutes(1))) func upsizedCDNCopies() {
        let up = ArticleImageExtractor.upsized(URL(string: "https://i.cdn.example/a/1.jpg?width=465&dpr=2&s=none")!)
        #expect(up?.query?.contains("width=1400") == true)
        #expect(up?.query?.contains("dpr=1") == true)
        #expect(ArticleImageExtractor.upsized(URL(string: "https://i.cdn.example/a/1.jpg?width=465&s=abc123")!) == nil)   // signed
        #expect(ArticleImageExtractor.upsized(URL(string: "https://i.cdn.example/a/1.jpg?w=2000")!) == nil)              // already big
        #expect(ArticleImageExtractor.upsized(URL(string: "https://blog.example/wp-content/uploads/pic-1024x576.jpg")!)?.lastPathComponent == "pic.jpg")
        #expect(ArticleImageExtractor.upsized(URL(string: "https://blog.example/pic.jpg")!) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func srcsetWithoutDescriptorOnFirstEntry() {
        let multiline = ArticleImageExtractor.largest(srcset: "a.jpg\n400w, b.jpg\n1600w")
        #expect(multiline?.url == "b.jpg" && multiline?.width == 1600)
        #expect(ArticleImageExtractor.largest(srcset: "a.jpg, b.jpg 2x")?.url == "b.jpg")
        #expect(ArticleImageExtractor.largest(srcset: "a.jpg 800w, b.jpg 1600w")?.width == 1600)
        #expect(ArticleImageExtractor.largest(srcset: "https://c.example/w_400,f_auto/a.jpg 400w, https://c.example/w_800,f_auto/a.jpg 800w")?.url
                == "https://c.example/w_800,f_auto/a.jpg")
    }

    @Test(.timeLimit(.minutes(1))) func isOffsiteHandlesShortNamesAndCompoundSuffixes() {
        func off(_ a: String, _ b: String) -> Bool { ArticleImageExtractor.isOffsite(URL(string: a)!, from: URL(string: b)!) }
        #expect(!off("https://cdn.abc.fm/x", "https://www.abc.fm/y"))
        #expect(!off("https://news.xyz.io/x", "https://www.xyz.io/y"))
        #expect(!off("https://www.bbc.co.uk/x", "https://news.bbc.co.uk/y"))
        #expect(off("https://foo.co.uk/x", "https://bar.co.uk/y"))
        #expect(off("https://abc.fm/x", "https://xyz.fm/y"))
        #expect(!off("https://foo.com.fm/x", "https://bar.com.fm/y"))   // "com" is only a suffix label under TLDs that define it
        #expect(off("https://foo.com.au/x", "https://bar.com.au/y"))
    }

    @Test(.timeLimit(.minutes(1))) func decodeEntitiesDecodesOnce() {
        #expect(ArticleImageExtractor.decodeEntities("a &amp;quot; b") == "a &quot; b")
        #expect(ArticleImageExtractor.decodeEntities("&amp;lt;") == "&lt;")
        #expect(ArticleImageExtractor.decodeEntities("x?a=1&amp;b=2") == "x?a=1&b=2")
    }

    @Test(.timeLimit(.minutes(1))) func dedupeKeyIgnoresSizeVariants() {
        let a = ArticleImageExtractor.dedupeKey(URL(string: "https://b.example/wp-content/uploads/2026/10/hero-1024x576.jpg")!)
        let b = ArticleImageExtractor.dedupeKey(URL(string: "https://b.example/wp-content/uploads/2026/10/hero.jpg")!)
        #expect(a == b)
    }

    @Test(.timeLimit(.minutes(1))) func junkFilterMatchesWordsNotSubstrings() {
        func junk(_ u: String, classes: String = "") -> Bool { ArticleImageExtractor.isJunk(URL(string: u)!, alt: nil, classes: classes) }
        #expect(!junk("https://a.example/silicon-valley-chips.jpg"))
        #expect(!junk("https://a.example/iconic-photo.jpg"))
        #expect(!junk("https://a.example/authority-report.jpg"))
        #expect(!junk("https://a.example/socialist-rally.jpg"))
        #expect(!junk("https://iconosquare.example/story.jpg"))
        #expect(junk("https://a.example/static/logo.png"))
        #expect(junk("https://a.example/img/site-logo-white.png"))
        #expect(junk("https://a.example/img/sitelogo.png"))
        #expect(junk("https://a.example/img/sitelogos.png"))
        #expect(!ArticleImageExtractor.isJunk(URL(string: "https://a.example/hero.jpg")!, alt: "Silicon Valley chips", classes: ""))
        #expect(ArticleImageExtractor.isJunk(URL(string: "https://a.example/hero.jpg")!, alt: "Company logo", classes: ""))
        #expect(junk("https://a.example/img/icons/x.png"))
        #expect(junk("https://a.example/a/avatar-jane.jpg"))
        #expect(junk("https://a.example/p.jpg", classes: "author-photo"))
        #expect(junk("https://ad.doubleclick.net/x.jpg"))
    }

    @Test(.timeLimit(.minutes(1))) func dedupeKeyKeepsGenericLongNamesApartButMergesHashIds() {
        func key(_ s: String) -> String { ArticleImageExtractor.dedupeKey(URL(string: s)!) }
        #expect(key("https://b.example/uploads/2026/11/featured-image.jpg") != key("https://b.example/uploads/2026/10/featured-image.jpg"))
        #expect(key("https://a.example/featured-image.jpg") != key("https://b.example/featured-image.jpg"))
        #expect(key("https://a.example/quarterlyreport2026.jpg") != key("https://b.example/quarterlyreport2026.jpg"))
        #expect(key("https://a.example/articleheader123456.jpg") != key("https://a.example/x/articleheader123456.jpg"))
        #expect(key("https://cdn.example/a/123e4567-e89b-12d3-a456-426614174000.jpg") == key("https://cdn.example/b/123e4567-e89b-12d3-a456-426614174000.jpg"))
        #expect(key("https://cdn.example/w_400/9f3a1c7e5b2d4f60.jpg") == key("https://cdn.example/w_800/9f3a1c7e5b2d4f60.jpg"))
    }
}
