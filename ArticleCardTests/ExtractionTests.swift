import Foundation
import Testing
@testable import ArticleCardCore

/// Runs the real pipeline (WebKit read + MetadataExtractor) over saved pages.
@MainActor
@Suite(.serialized)
struct ExtractionTests {
    struct Expected: Sendable {
        let file: String, url: String, publication: String, headline: String, byline: String, date: String, subheadStart: String
    }

    nonisolated static let cases: [Expected] = [
        .init(file: "nytimes", url: "https://www.nytimes.com/2017/10/05/us/harvey-weinstein-harassment-allegations.html",
              publication: "The New York Times", headline: "Harvey Weinstein Paid Off Sexual Harassment Accusers for Decades",
              byline: "By Jodi Kantor and Megan Twohey", date: "Oct. 5, 2017", subheadStart: "An investigation by The New York Times"),
        .init(file: "guardian", url: "https://www.theguardian.com/world/2013/jun/06/nsa-phone-records-verizon-court-order",
              publication: "The Guardian", headline: "NSA collecting phone records of millions of Verizon customers daily",
              byline: "By Glenn Greenwald", date: "June 6, 2013", subheadStart: "Exclusive: Top secret court order"),
        .init(file: "atlantic", url: "https://www.theatlantic.com/magazine/archive/2014/06/the-case-for-reparations/361631/",
              publication: "The Atlantic", headline: "The Case for Reparations",
              byline: "By Ta-Nehisi Coates", date: "May 21, 2014", subheadStart: "Two hundred fifty years of slavery"),
        .init(file: "washingtonpost", url: "https://www.washingtonpost.com/politics/trump-recorded-having-extremely-lewd-conversation-about-women-in-2005/2016/10/07/3b9ce776-8cb4-11e6-bf8a-3d26847eeed4_story.html",
              publication: "The Washington Post", headline: "Trump recorded having extremely lewd conversation about women in 2005",
              byline: "By David A. Fahrenthold", date: "Oct. 7, 2016", subheadStart: "On soap opera set"),
        .init(file: "politico", url: "https://www.politico.com/news/2022/05/02/supreme-court-abortion-draft-opinion-00029473",
              publication: "Politico", headline: "Supreme Court has voted to overturn abortion rights, draft opinion shows",
              byline: "By Josh Gerstein and Alexander Ward", date: "May 2, 2022", subheadStart: "\u{201C}We hold that Roe and Casey must be overruled"),
        .init(file: "bulwark", url: "https://www.thebulwark.com/p/david-french-and-suhas-subramanyam",
              publication: "The Bulwark", headline: "David French and Suhas Subramanyam: The Superpower Folded in Front of the Whole World",
              byline: "By Tim Miller", date: "April 8, 2026", subheadStart: "Trump showed that he is completely unequipped"),
    ]

    @Test(arguments: cases)
    func fixture(_ expected: Expected) async throws {
        let file = try #require(Bundle.module.url(forResource: expected.file, withExtension: "html", subdirectory: "Fixtures"))
        let html = try String(contentsOf: file, encoding: .utf8)
        let fetcher = PageFetcher()
        let page = try await fetcher.snapshot(html: html, baseURL: URL(string: expected.url)!)
        withExtendedLifetime(fetcher) {}
        let article = MetadataExtractor.extract(page, timeZone: TimeZone(identifier: "America/New_York")!)

        #expect(article.publicationName == expected.publication)
        #expect(article.headline == expected.headline)
        #expect(article.byline == expected.byline)
        #expect(article.date == expected.date)
        #expect(article.subhead.hasPrefix(expected.subheadStart))
        #expect(article.domain == Domain.normalise(URL(string: expected.url)!))
        #expect(article.imageURL != nil)
        #expect(!article.logoCandidates.isEmpty)
    }
}
