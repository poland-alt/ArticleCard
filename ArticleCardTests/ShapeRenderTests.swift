import AppKit
import Testing
@testable import ArticleCardCore

struct ShapeRenderTests {
    @MainActor @Test func interactiveLayoutMatchesFreshExport() async throws {
        _ = NSApplication.shared
        let renderer = CardRenderer()
        var content = CardContent()
        content.headline = "How the neighborhood saved its last bookstore from closing"
        content.subhead = "Readers organized a campaign to reopen the store."
        content.logo = LibraryTests().samplePNG()
        content.image = LibraryTests().samplePNG(width: 640, height: 360)
        var options = CardOptions()
        options.showImage = true
        options.sizes[.headline] = 150
        options.offsets[.headline] = CardOffset(x: 30, y: 20)
        let initial = try await renderer.preview(content, options: options)
        #expect(initial.image.width == 1600)
        options.cardShape = .square
        options.photoShape = .fourFive
        options.sizes = [.logo: 135]
        options.offsets = [.logo: CardOffset(x: -12, y: 10)]
        options.alignments[.logo] = .right
        options.logoShadow = true
        options.theme = .dark
        let preview = try await renderer.preview(content, options: options)
        let export = try await renderer.render(content, options: options)
        let fresh = try await CardRenderer().render(content, options: options)
        #expect(preview.canvas == fresh.canvas)
        #expect(preview.rects == fresh.rects)
        #expect(preview.sizes == fresh.sizes)
        #expect(preview.image.width == 1400 && preview.image.height == 1400)
        #expect(export.image.width == 2800 && export.image.height == 2800)
        let actual = try #require(export.image.dataProvider?.data as Data?)
        let expected = try #require(fresh.image.dataProvider?.data as Data?)
        #expect(actual.elementsEqual(expected))
    }

    @MainActor @Test func rendersAllTextOnlyShapes() async throws {
        _ = NSApplication.shared
        let renderer = CardRenderer()
        var content = CardContent()
        content.publicationName = "The City Ledger"
        content.headline = "How a Local Newsroom Found Its Audience When the Last Daily Paper Closed"
        content.subhead = "The reporters started by asking readers what they wanted to know about their neighborhood."
        content.byline = "By Alex Smith"
        let formats: [(CardShape, Int, Int)] = [(.wide, 3200, 1800), (.fourFive, 2400, 3000),
                                               (.threeFour, 2400, 3200), (.square, 2800, 2800)]
        for (shape, width, height) in formats {
            var options = CardOptions()
            options.cardShape = shape
            let result = try await renderer.render(content, options: options)
            #expect(result.image.width == width)
            #expect(result.image.height == height)
            #expect(!result.headlineTruncated)
            #expect(!result.droppedSubhead)
            for element in [CardElement.headline, .subhead, .meta] {
                let rect = try #require(result.rects[element])
                #expect(result.cardRect.contains(rect))
            }
        }
    }
}

extension ShapeRenderTests {
    @MainActor @Test func onlyVisibleElementsHaveInspectorControls() async throws {
        _ = NSApplication.shared
        let renderer = CardRenderer()
        var content = CardContent()
        var options = CardOptions()
        content.headline = "  "
        content.subhead = "A hidden subtitle"
        content.image = LibraryTests().samplePNG()
        content.credit = "  "
        options.showSubhead = false
        options.showImage = true
        let photoOnly = try await renderer.render(content, options: options)
        #expect(Set(photoOnly.rects.keys) == [.image])

        content.headline = "Opening day"
        content.date = "June 5"
        content.credit = "Photo by Alex Smith"
        options.showSubhead = true
        let withCredit = try await renderer.render(content, options: options)
        #expect(Set(withCredit.rects.keys) == [.headline, .meta, .subhead, .image, .credit])

        options.showCredit = false
        content.date = ""
        content.byline = "By Alex Smith"
        let withoutCredit = try await renderer.render(content, options: options)
        #expect(Set(withoutCredit.rects.keys) == [.headline, .meta, .subhead, .image])

        options.showImage = false
        options.showCredit = true
        content.byline = ""
        content.subhead = ""
        let headlineOnly = try await renderer.render(content, options: options)
        #expect(Set(headlineOnly.rects.keys) == [.headline])
    }
}
