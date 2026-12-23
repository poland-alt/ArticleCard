import Foundation
import CoreGraphics
import Testing
@testable import ArticleCardCore

@Suite struct CleanUpTests {
    @Test func stripsSiteNameFromHeadline() {
        #expect(MetadataExtractor.cleanHeadline("Senate Passes Budget Bill - The New York Times", siteNames: ["The New York Times"]) == "Senate Passes Budget Bill")
        #expect(MetadataExtractor.cleanHeadline("Senate Passes Budget Bill | New York Times", siteNames: ["The New York Times"]) == "Senate Passes Budget Bill")
        #expect(MetadataExtractor.cleanHeadline("Budget Bill - What Comes Next", siteNames: ["Politico"]) == "Budget Bill - What Comes Next")
    }

    @Test func joinsAuthors() {
        #expect(MetadataExtractor.byline([]) == "")
        #expect(MetadataExtractor.byline(["A"]) == "By A")
        #expect(MetadataExtractor.byline(["A", "B"]) == "By A and B")
        #expect(MetadataExtractor.byline(["A", "B", "C"]) == "By A, B and C")
        #expect(MetadataExtractor.splitNames("By Jane Doe and John Smith | Updated Dec. 5, 2026") == ["Jane Doe", "John Smith"])
        #expect(MetadataExtractor.splitNames("Reuters") == ["Reuters"])
    }

    @Test func formatsDatesOneWay() {
        let ny = TimeZone(identifier: "America/New_York")!
        #expect(MetadataExtractor.formatDate("2026-12-05T09:30:00-05:00", timeZone: ny) == "Dec. 5, 2026")
        #expect(MetadataExtractor.formatDate("2026-12-06T02:00:00Z", timeZone: ny) == "Dec. 5, 2026")      // UTC shown in local time
        #expect(MetadataExtractor.formatDate("2026-12-05", timeZone: ny) == "Dec. 5, 2026")
        #expect(MetadataExtractor.formatDate("December 5, 2026", timeZone: ny) == "Dec. 5, 2026")
        #expect(MetadataExtractor.formatDate("5 March 2024", timeZone: ny) == "March 5, 2024")
        #expect(MetadataExtractor.formatDate("Sept. 9, 2025 at 4:00 p.m.", timeZone: ny) == "Sept. 9, 2025")
        #expect(MetadataExtractor.formatDate("yesterday", timeZone: ny) == nil)
    }

    @Test func usesPublishDateNotUpdatedDate() {
        var page = PageSnapshot()
        page.url = "https://www.example.com/story"
        page.jsonLD = [#"{"@type":"NewsArticle","headline":"A Headline That Is Long Enough","datePublished":"2026-12-05T10:00:00-05:00","dateModified":"2026-12-07T10:00:00-05:00","author":[{"@type":"Person","name":"A B"},{"@type":"Person","name":"C D"},{"@type":"Person","name":"E F"}],"description":"A headline that is long enough"}"#]
        let article = MetadataExtractor.extract(page)
        #expect(article.date == "Dec. 5, 2026")
        #expect(article.byline == "By A B, C D and E F")
        #expect(article.subhead == "")          // dropped: it only repeats the headline
    }

    @Test func normalisesDomains() {
        #expect(Domain.normalise("www.nytimes.com") == "nytimes.com")
        #expect(Domain.normalise("cooking.nytimes.com") == "nytimes.com")
        #expect(Domain.normalise("www.bbc.co.uk") == "bbc.co.uk")
        #expect(Domain.isValid("nytimes.com"))
        #expect(!Domain.isValid("../etc/passwd"))
        #expect(!Domain.isValid("a b.com"))
    }
}

@Suite struct SafetyTests {
    @Test func acceptsOnlyPublicWebLinks() {
        let ok = { (s: String) in HostSafety.looksAcceptable(URL(string: s)!) }
        #expect(ok("https://www.nytimes.com/a"))
        #expect(!ok("file:///etc/passwd"))
        #expect(!ok("ftp://example.com/x"))
        #expect(!ok("http://localhost:8080/"))
        #expect(!ok("http://127.0.0.1/"))
        #expect(!ok("http://10.0.0.5/"))
        #expect(!ok("http://192.168.1.1/"))
        #expect(!ok("http://172.20.0.1/"))
        #expect(!ok("http://169.254.169.254/latest/meta-data"))
        #expect(!ok("http://[::1]/"))
        #expect(!ok("http://printer.local/"))
        #expect(!ok("http://2130706433/"))
        #expect(!ok("http://intranet/"))
        #expect(CardPipeline.parseLink("nytimes.com/story") != nil)
        #expect(CardPipeline.parseLink("javascript:alert(1)") == nil)
    }

    @Test func escapesEverythingFromThePage() throws {
        var content = CardContent()
        content.headline = #"<script>alert(1)</script> & "quotes" {{{css}}}"#
        content.subhead = "<img src=x onerror=alert(1)>"
        content.byline = "By </footer><b>bold</b>"
        content.date = "{{headline}}"
        content.publicationName = "<i>Pub</i>"
        content.headlineFont = ResolvedFont(wanted: "", family: #"x"; } body { display:none } "#, weight: 700, match: .system)
        let html = try CardRenderer.html(content, options: CardOptions())
        #expect(!html.contains("<script>alert"))
        #expect(html.contains("&lt;script&gt;alert(1)&lt;/script&gt; &amp; &quot;quotes&quot; {{{css}}}"))
        #expect(!html.contains("<img src=x"))
        #expect(!html.contains("<b>bold</b>"))
        #expect(html.contains(#"<span class="date">{{headline}}</span>"#))
        #expect(!html.contains("display:none }"))
    }

    @Test func dropsEmptyElements() throws {
        var content = CardContent()
        content.headline = "Only a headline"
        let html = try CardRenderer.html(content, options: CardOptions())
        #expect(!html.contains("<footer"))
        #expect(!html.contains(#"id="subhead""#))
        #expect(!html.contains("<figure"))
    }

    @Test func sanitisesSVG() {
        let dirty = ##"<svg xmlns="http://www.w3.org/2000/svg" onload="x()"><script>alert(1)</script><image href="https://evil.example/a.png"/><path d="M0 0h10v10z" style="fill:url(https://evil.example/x)"/><use href="#ok"/></svg>"##
        let clean = String(data: LogoResolver.sanitiseSVG(Data(dirty.utf8))!, encoding: .utf8)!
        #expect(!clean.contains("script"))
        #expect(!clean.contains("onload"))
        #expect(!clean.contains("evil.example"))
        #expect(clean.contains(##"href="#ok""##))
        #expect(clean.contains("M0 0h10v10z"))
    }
}

@Suite struct LibraryTests {
    func tempLibrary() -> LogoLibrary {
        LogoLibrary(root: FileManager.default.temporaryDirectory.appendingPathComponent("articlecard-tests-\(UUID().uuidString)"))
    }

    func samplePNG(width: Int = 120, height: Int = 30) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 10, y: 5, width: width - 20, height: height - 10))
        return ImageTools.pngData(ctx.makeImage()!)!
    }

    @MainActor @Test func manualEntryUsesSelectedPublicationOrStartsBlank() async throws {
        let library = tempLibrary()
        let pipeline = CardPipeline(library: library)
        let saved = try await library.saveLogo(domain: "example.com", name: "The Ledger",
                                               imageData: samplePNG(), dark: false)
        try library.setFont(domain: saved.domain, headline: "Charter", body: "Helvetica Neue")
        let card = await pipeline.prepareManual(link: nil, domain: saved.domain)
        #expect(card.article.publicationName == "The Ledger")
        #expect(card.article.url == nil && card.article.headline.isEmpty)
        #expect(card.logoForLight != nil)
        #expect(card.headlineFont.family == "Charter")
        #expect(card.bodyFont.family == "Helvetica Neue")
        let blank = await pipeline.prepareManual(link: nil)
        #expect(blank.article.publicationName.isEmpty && blank.publication == nil)
        #expect(blank.logoForLight == nil && blank.logoForDark == nil)
    }

    @MainActor @Test func customLogoIsReversibleAndCardOnly() async throws {
        let library = tempLibrary()
        let pipeline = CardPipeline(library: library)
        var article = Article()
        article.domain = "example.com"
        article.publicationName = "The City Ledger"
        var card = PreparedCard(article: article)
        let original = try #require(await LogoResolver.prepare(samplePNG(), sourceURL: "", label: "page"))
        let custom = try #require(await LogoResolver.prepare(samplePNG(width: 200), sourceURL: "", label: "local.png"))
        card.apply(original)
        card.customLogo = custom
        card.useCustomLogo = true
        var options = CardOptions()
        for theme in CardTheme.allCases {
            options.theme = theme
            #expect(card.content(options).content.logo == custom.png)
        }
        let saved = try pipeline.saveToLibrary(&card)
        #expect(library.logoData(saved, dark: false) == original.png)
        #expect(card.content(options).content.logo == custom.png)
        options.theme = .light
        card.useCustomLogo = false
        #expect(card.content(options).content.logo == original.png)
        var manual = PreparedCard(article: article)
        manual.customLogo = custom
        manual.useCustomLogo = true
        #expect(manual.content(options).content.logo == custom.png)
        manual.useCustomLogo = false
        #expect(manual.content(options).content.logo == nil)
    }

    @Test func savesReusesAndRemoves() async throws {
        let library = tempLibrary()
        try await library.saveLogo(domain: "www.cooking.nytimes.com", name: "The New York Times", imageData: samplePNG())
        let entry = try #require(library.publication(for: "nytimes.com"))
        #expect(entry.file == "nytimes.com.png")
        #expect(library.logoData(entry, dark: false) != nil)

        // A second library on the same folder sees it: the index is on disk.
        #expect(LogoLibrary(root: library.root).publication(for: "www.nytimes.com")?.name == "The New York Times")

        try library.setFont(domain: "nytimes.com", headline: "Libre Caslon Text")
        #expect(library.publication(for: "nytimes.com")?.headlineFont == "Libre Caslon Text")
        try library.remove(domain: "nytimes.com")
        #expect(library.publication(for: "nytimes.com") == nil)
        #expect(!FileManager.default.fileExists(atPath: library.logosFolder.appendingPathComponent("nytimes.com.png").path))
    }

    @Test func exportsAndImports() async throws {
        let a = tempLibrary(), b = tempLibrary()
        try await a.saveLogo(domain: "politico.com", name: "Politico", imageData: samplePNG())
        #expect(try b.importData(a.exportData()) == 1)
        #expect(b.publication(for: "politico.com")?.name == "Politico")
        #expect(b.logoData(b.publication(for: "politico.com")!, dark: false) != nil)
    }

    @Test func rejectsBadImports() throws {
        let library = tempLibrary()
        let png = samplePNG().base64EncodedString()
        func item(_ extra: String) -> Data {
            Data(#"{"format":"articlecard-library","version":1,"publications":[{\#(extra)}]}"#.utf8)
        }
        #expect(throws: LibraryError.self) { try library.importData(Data("not json".utf8)) }
        #expect(throws: LibraryError.self) { try library.importData(Data(#"{"format":"other","version":1,"publications":[]}"#.utf8)) }
        #expect(throws: LibraryError.self) { try library.importData(item(#""domain":"../../evil","name":"x""#)) }
        #expect(throws: LibraryError.self) { try library.importData(item(#""domain":"a.com","name":"x","file":"../../x.png""#)) }
        #expect(throws: LibraryError.self) { try library.importData(item(#""domain":"a.com","name":"x","logo_png":"aGVsbG8=""#)) }
        #expect(throws: LibraryError.self) { try library.importData(item(#""domain":"a.com","name":"x","source_url":"file:///etc/passwd""#)) }
        #expect(library.publications.isEmpty)
        #expect(try library.importData(item(#""domain":"a.com","name":"A","logo_png":"\#(png)""#)) == 1)
    }
}

@Suite struct PSDTests {
    @Test func packBitsRoundTrips() {
        func unpack(_ data: [UInt8]) -> [UInt8] {
            var out: [UInt8] = [], i = 0
            while i < data.count {
                let n = Int(Int8(bitPattern: data[i])); i += 1
                if n >= 0 { out += data[i..<i + n + 1]; i += n + 1 }
                else if n != -128 { out += [UInt8](repeating: data[i], count: 1 - n); i += 1 }
            }
            return out
        }
        var rng = SystemRandomNumberGenerator()
        for length in [0, 1, 2, 3, 127, 128, 129, 300, 1000] {
            let row = (0..<length).map { i in i % 37 < 20 ? UInt8(7) : UInt8.random(in: 0...3, using: &rng) }
            var packed: [UInt8] = []
            PSDExporter.packBits(row, into: &packed)
            #expect(unpack(packed) == row)
        }
    }

    @Test func writesAReadableLayeredFile() throws {
        func image(_ rect: CGRect) -> CGImage {
            let ctx = CGContext(data: nil, width: 64, height: 36, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(rect)
            return ctx.makeImage()!
        }
        let data = try PSDExporter.data(composite: image(CGRect(x: 0, y: 0, width: 64, height: 36)),
                                        layers: [.init(name: "Card background", image: image(CGRect(x: 0, y: 0, width: 64, height: 36))),
                                                 .init(name: "Headline", image: image(CGRect(x: 8, y: 8, width: 20, height: 10))),
                                                 .init(name: "Empty", image: image(.zero))])
        #expect(String(data: data.prefix(4), encoding: .ascii) == "8BPS")
        #expect(data.range(of: Data("Card background".utf8)) != nil)
        #expect(data.range(of: Data("Empty".utf8)) == nil)          // empty layers are left out
        // macOS can open it, at the right size.
        let decoded = try #require(ImageTools.cgImage(from: data))
        #expect(decoded.width == 64 && decoded.height == 36)
    }
}

struct DesignTests {
    @Test func customColorsUseOnlyKnownPropertiesAndRGB() throws {
        var options = CardOptions()
        options.theme = .dark
        options.colors = ["card-bg": 0xff123456, "text": 0x000abc, "unknown": 0xffffff]
        let html = try CardRenderer.html(CardContent(), options: options)
        #expect(html.contains("body.theme-dark {"))
        #expect(html.contains("--card-bg: #123456;"))
        #expect(html.contains("--text: #000abc;"))
        #expect(!html.contains("--unknown:"))
    }

    @Test func styleRoundTrip() throws {
        var options = CardOptions()
        options.sizes[.headline] = 63
        options.logoShadow = true
        options.fonts[.meta] = "Georgia"
        options.colors = ["text": 0xb21544]
        let saved = try JSONEncoder().encode(["Editorial": options])
        let decoded = try JSONDecoder().decode([String: CardOptions].self, from: saved)
        #expect(decoded["Editorial"] == options)
    }
}

struct CardShapeTests {
    @Test(arguments: CardShape.allCases)
    func textOnlyShapeAndFilename(_ shape: CardShape) throws {
        var options = CardOptions()
        options.cardShape = shape
        options.photoShape = .square
        var content = CardContent()
        content.headline = "A headline without a photo"
        for requested in [false, true] {
            options.showImage = requested
            let html = try CardRenderer.html(content, options: options)
            #expect(html.contains("class=\"shape-\(shape.rawValue) photo-full "))
            #expect(html.contains("theme-light text-only"))
            #expect(!html.contains("<figure"))
            let name = CardPipeline.fileName(for: Article(), options: options)
            #expect(name == (shape == .wide ? "card" : "card-\(shape.rawValue)"))
        }
    }
}
