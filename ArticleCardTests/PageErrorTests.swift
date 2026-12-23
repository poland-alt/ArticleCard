import AppKit
import Testing
@testable import ArticleCardCore

@MainActor
struct PageErrorTests {
    @Test func attributesVisibleMessagesAndIgnoresUnrelatedAlerts() async throws {
        _ = NSApplication.shared
        let fetcher = PageFetcher()
        let html = """
        <div class="error-message" hidden>Hidden error</div>
        <div role="alert">Please <strong>sign in</strong> to view this page.</div>
        """
        var page = try await fetcher.snapshot(html: html, baseURL: URL(string: "about:blank")!)
        page.url = "https://news.example/story"
        #expect(PageFetcher.pageError(page) == .pageMessage("news.example\n“Please sign in to view this page.”"))
        page.h1 = "A real article headline"
        #expect(PageFetcher.pageError(page) == nil)
        page.statusCode = 403
        let message = PageFetcher.pageError(page)?.localizedDescription ?? ""
        #expect(message.contains("403") && message.contains("Please sign in"))
    }

    @Test func distinguishesMissingMetadataFromHTTPFailures() {
        var page = PageSnapshot()
        page.url = "https://news.example/story"
        page.statusCode = 200
        #expect(PageFetcher.pageError(page) == .missingMetadata)
        page.statusCode = 503
        #expect(PageFetcher.pageError(page)?.localizedDescription.contains("HTTP 503") == true)
        page.siteMessage = "Try again.\n\u{202e}" + String(repeating: "X", count: 500)
        let message = PageFetcher.pageError(page)?.localizedDescription ?? ""
        #expect(message.hasSuffix("…”") && !message.contains("\u{202e}"))
    }
}
