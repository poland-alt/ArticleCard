import AppKit
import Testing
@testable import ArticleCardCore

@MainActor
struct TypographyTests {
    @Test func resolvesNewsFacesWithoutRenderingArticles() async throws {
        let resolver = FontResolver(cacheFolder: FileManager.default.temporaryDirectory)
        let headline = await resolver.resolve(wanted: ["nyt-cheltenham", "serif"], weight: 700,
                                              italic: true, saved: nil, role: .headline)
        #expect(headline.family == "Charter")
        #expect(headline.italic && headline.weight == 700)
        let publisher = await resolver.resolve(wanted: ["nyt-cheltenham", "Georgia", "serif"],
                                               weight: 700, italic: true, saved: nil, role: .headline)
        #expect(publisher.family == "Georgia")
        let body = await resolver.resolve(wanted: ["nyt-imperial", "serif"], weight: 400,
                                          italic: false, saved: nil, role: .body)
        #expect(body.family == "Georgia")
        let narrow = await resolver.resolve(wanted: ["nyt-cheltenham", "Helvetica Neue", "serif"],
                                            weight: 300, italic: false, saved: nil, role: .body)
        #expect(narrow.family == "Helvetica Neue" && narrow.weight == 300)
        let missing = await resolver.resolve(wanted: ["Didot", "Charter"], weight: 700,
                                             italic: true, saved: nil, role: .headline)
        #expect(missing.family == "Charter" && missing.italic)
    }

    @Test func readsEpisodeHeadingAndShortSubtitle() async throws {
        let html = """
        <article style="font: 400 16px Georgia">
          <h2>Unrelated section</h2>
          <div class="dt-post-show-heading">
            <h2 class="dt-post-show-title" style="font: 700 34px Charter">Episode title</h2>
            <p class="dt-post-show-subtitle" style="font: italic 400 20px Helvetica">A short subtitle.</p>
          </div>
        </article>
        """
        let fetcher = PageFetcher()
        let page = try await fetcher.snapshot(html: html, baseURL: URL(string: "https://example.com/p/show")!)
        let fonts = MetadataExtractor.extract(page).fonts
        #expect(page.h1 == "Episode title")
        #expect(page.deck == "A short subtitle.")
        #expect(fonts.headlineFromBody == false && fonts.subheadFromBody == false)
        #expect(fonts.headlineFamilies.first == "Charter" && fonts.headlineWeight == 700)
        #expect(fonts.bodyFamilies.first == "Helvetica" && fonts.bodyItalic == true)
    }

    @Test func readsNestedTypeAndSecondaryFaces() async throws {
        let html = """
        <article><h1><span style="font: italic 700 36px Georgia">How the town restored its pier</span></h1>
        <p class="subhead" style="font: italic 400 18px Georgia">Workers finished the repairs last Friday.</p>
        <div class="byline"><a rel="author" style="font: 500 16px Helvetica">Alex Smith</a></div>
        <time datetime="2026-01-01" style="font: 300 14px Helvetica">January 1</time></article>
        """
        let fetcher = PageFetcher()
        let page = try await fetcher.snapshot(html: html, baseURL: URL(string: "https://example.com/story")!)
        let article = MetadataExtractor.extract(page)
        #expect(article.fonts.headlineWeight == 700)
        #expect(article.fonts.headlineItalic)
        #expect(article.fonts.bodyItalic == true)
        #expect(article.fonts.byline?.weight == "500")
        #expect(article.fonts.date?.weight == "300")
        #expect(FontResolver.aliases("nyt-cheltenham").contains("Cheltenham"))
    }

    @Test func reloadResolvesCurrentFacesAndExplainsChoices() async throws {
        let pipeline = CardPipeline(library: LibraryTests().tempLibrary())
        var article = Article()
        article.domain = "example.com"
        article.url = URL(string: "https://example.com/one")
        article.fonts.headlineFamilies = ["Georgia"]
        article.fonts.headlineItalic = true
        article.fonts.bodyFamilies = ["Charter"]
        article.byline = "Alex"
        article.fonts.byline = .init(family: "Georgia", weight: "400", style: "normal")
        let first = await pipeline.prepare(article)

        article.fonts.headlineFamilies = ["Helvetica"]
        article.fonts.headlineItalic = false
        article.fonts.headlineWeight = 400
        article.fonts.bodyFamilies = ["Georgia"]
        article.fonts.byline = nil
        article.byline = "Pat"
        let reload = await pipeline.prepare(article)
        #expect(reload.article.byline == "Pat")
        #expect(first.fontDiagnostics.contains("Georgia · 700 italic"))
        #expect(reload.headlineFont.family == "Helvetica")
        #expect(!reload.headlineFont.italic && reload.headlineFont.weight == 400)
        #expect(reload.bodyFont.family == "Georgia")
        #expect(reload.bylineFont == nil)
        #expect(reload.fontDiagnostics.contains("No separate font detected"))
        #expect(!reload.fontDiagnostics.contains("Alex"))
    }

    @Test func explainsSkippedCandidates() async {
        let resolver = FontResolver(cacheFolder: FileManager.default.temporaryDirectory)
        let face = await resolver.resolve(wanted: ["test-private-font", "Georgia", "serif"],
                                          weight: 700, italic: true, saved: nil, role: .headline)
        let report = face.diagnostics.joined(separator: "\n")
        #expect(report.contains("test-private-font, Georgia, serif"))
        #expect(report.contains("700 italic"))
        #expect(report.contains("Google Fonts lookup skipped"))
        #expect(report.contains("publication fallback"))
        #expect(face.family == "Georgia")
    }

    @Test func rejectsMislabeledFontCache() {
        let css = "@font-face { font-family: Test; font-style: italic; font-weight: 400; }"
        #expect(!FontResolver.matches(css, weight: 700, italic: true))
        #expect(!FontResolver.matches(css, weight: 400, italic: false))
        #expect(FontResolver.matches(css, weight: 400, italic: true))
        #expect(FontResolver.matches(css.replacingOccurrences(of: "400", with: "200 800"), weight: 625, italic: true))
        #expect(MetadataExtractor.weight("625", fallback: 700) == 625)
        #expect(MetadataExtractor.isSlanted("oblique 12deg"))
    }

    @Test func editorialStyleReplacesSourceFonts() throws {
        var card = PreparedCard(article: Article())
        card.headlineFont.italic = true
        card.bodyFont.italic = true
        var options = CardOptions()
        options.fonts[.headline] = "Didot"
        let source = try CardRenderer.html(card.content(options).content, options: options)
        #expect(source.contains("--body-style: italic;"))
        options.editorial = true
        let html = try CardRenderer.html(card.content(options).content, options: options)
        #expect(html.contains("--headline-font: \"Charter\""))
        #expect(!html.contains("Didot"))
        #expect(html.contains("--body-style: normal;"))
        #expect(html.contains("--headline-style: normal;"))
    }
}
