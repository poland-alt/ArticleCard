import AppKit
import Testing
@testable import ArticleCardCore

struct FirstPreviewTests {
    @MainActor @Test func logoPixelsOnFirstSnapshot() async throws {
        _ = NSApplication.shared
        var article = Article()
        article.headline = "Spring at the riverfront"
        article.publicationName = "City Ledger"
        let ctx = try #require(CGContext(data: nil, width: 1600, height: 400, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 720, height: 400))
        ctx.fill(CGRect(x: 880, y: 0, width: 720, height: 400))
        let mark = try #require(ctx.makeImage())
        let source = try #require(ImageTools.pngData(mark))
        let logo = try #require(await LogoResolver.prepare(source, sourceURL: "", label: "test"))
        for theme in CardTheme.allCases {
            var card = PreparedCard(article: article)
            card.apply(logo)
            card.image = LibraryTests().samplePNG(width: 2400, height: 1600)
            var options = CardOptions()
            options.theme = theme
            options.showImage = true
            // Each renderer creates a fresh WebKit view. Inspect ink, not just the header box.
            let renderer = CardRenderer()
            let first = try await renderer.render(card.content(options).content, options: options)
            let bounds = try #require(first.rects[.logo])
            func ink(_ image: CGImage) throws -> CGFloat {
                let bitmap = NSBitmapImageRep(cgImage: image)
                let scale = CardRenderer.exportScale
                let pixel = try #require(bitmap.colorAt(x: Int(bounds.minX + 30) * scale,
                                                        y: Int(bounds.midY) * scale))
                return pixel.redComponent
            }
            let photo = try #require(first.rects[.image])
            let bitmap = NSBitmapImageRep(cgImage: first.image)
            let scale = CardRenderer.exportScale
            let center = try #require(bitmap.colorAt(x: Int(photo.midX) * scale, y: Int(photo.midY) * scale))
            #expect(center.redComponent < 0.1)
            let value = try ink(first.image)
            #expect(theme == .light ? value < 0.1 : value > 0.9)
            for enabled in [true, false, true] {
                options.logoShadow = enabled
                let frame = try await renderer.render(card.content(options).content, options: options)
                let png = try #require(ImageTools.cgImage(from: frame.png))
                let pixels = NSBitmapImageRep(cgImage: png)
                let sample = try #require(pixels.colorAt(x: Int(photo.midX) * scale, y: Int(photo.midY) * scale))
                #expect(sample.redComponent == center.redComponent)
            }
            options.showSubhead.toggle()
            let second = try await renderer.render(card.content(options).content, options: options)
            #expect(try ink(second.image) == value)
        }
    }
}
