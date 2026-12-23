import AppKit
import Testing
@testable import ArticleCardCore

struct StandardStyleTests {
    private func luminance(_ rgb: UInt32) -> Double {
        func linear(_ value: UInt32) -> Double {
            let c = Double(value & 255) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb >> 16) + 0.7152 * linear(rgb >> 8) + 0.0722 * linear(rgb)
    }

    @Test func textContrastAndPersistence() throws {
        for style in StandardStyle.allCases {
            for theme in CardTheme.allCases {
                var options = CardOptions()
                options.editorial = true
                options.standardStyle = style
                options.theme = theme
                let palette = options.effectiveColors
                #expect(palette["card-bg"] == nil)
                let bg = luminance(theme == .light ? 0xffffff : 0x131313)
                for ink in StandardStyle.Ink.allCases {
                    let rgb = ink.rgb(theme)
                    #expect(rgb == (rgb & 255) * 0x010101)
                    let fg = luminance(rgb)
                    #expect((max(bg, fg) + 0.05) / (min(bg, fg) + 0.05) >= 4.5)
                }
                for key in ["text", "text-soft", "text-muted"] {
                    let fg = luminance(try #require(palette[key]))
                    let contrast = (max(bg, fg) + 0.05) / (min(bg, fg) + 0.05)
                    #expect(contrast >= 4.5)
                }
                let data = try JSONEncoder().encode(options)
                #expect(try JSONDecoder().decode(CardOptions.self, from: data) == options)
                options.colors = ["text": 0x123456]
                #expect(options.effectiveColors == palette)
                options.standardInks = ["text": .soft]
                #expect(options.effectiveColors["text"] == StandardStyle.Ink.soft.rgb(theme))
                let saved = try JSONEncoder().encode(options)
                #expect(try JSONDecoder().decode(CardOptions.self, from: saved) == options)
                options.editorial = false
                #expect(options.effectiveColors == ["text": 0x123456])
            }
        }
    }

    @MainActor @Test func literaryUsesRealItalicForSubheadOnly() throws {
        let face = try #require(StandardStyle.literary.design.subheadFace)
        #expect(face.italic && face.family == "Baskerville")
        #expect(FontResolver.closestWeight(face.family, to: face.weight, italic: true) == face.weight)
        var options = CardOptions()
        options.editorial = true
        for style in StandardStyle.allCases {
            options.standardStyle = style
            let content = PreparedCard(article: Article()).content(options).content
            let html = try CardRenderer.html(content, options: options)
            #expect(html.contains("--subhead-style: italic;") == (style == .literary))
            #expect(!content.headlineFont.italic && !content.bodyFont.italic)
            if style == .literary {
                #expect(html.contains("--subhead-font: \"Baskerville\""))
                #expect(content.bodyFont.family == "Gill Sans")
            }
        }
    }

    @MainActor @Test func standardLayouts() async throws {
        _ = NSApplication.shared
        let renderer = CardRenderer()
        var article = Article()
        article.publicationName = "The City Ledger"
        article.headline = "A New Chapter for the Old Riverfront"
        article.subhead = "The city’s first waterfront library opens its doors this spring."
        article.byline = "By Alex Smith"
        article.date = "April 12, 2026"
        article.credit = "City Archives"
        var card = PreparedCard(article: article)
        card.image = LibraryTests().samplePNG(width: 480, height: 320)
        var options = CardOptions()
        options.editorial = true
        for style in StandardStyle.allCases {
            options.standardStyle = style
            for shape in CardShape.allCases {
                options.cardShape = shape
                for photo in [false, true] {
                    options.showImage = photo
                    options.theme = photo ? .dark : .light
                    let output = try await renderer.render(card.content(options).content, options: options)
                    #expect(!output.headlineTruncated)
                    #expect(!output.droppedSubhead)
                    #expect((output.rects[.image] != nil) == photo)
                    for rect in output.rects.values { #expect(output.cardRect.contains(rect)) }
                    if let path = ProcessInfo.processInfo.environment["ARTICLE_CARD_STYLE_SAMPLES"], shape == .wide {
                        let file = URL(fileURLWithPath: path).appendingPathComponent(style.rawValue + options.theme.rawValue + ".png")
                        try output.png.write(to: file)
                    }
                }
            }
        }
    }
}
