import AppKit
import Testing
@testable import ArticleCardCore

struct LogoShadowTests {
    @MainActor @Test func scalesLogoInPreviewAndExport() async throws {
        _ = NSApplication.shared
        let renderer = CardRenderer()
        var content = CardContent()
        content.headline = "Logo scaling"
        content.logo = LibraryTests().samplePNG(width: 120, height: 60)
        var options = CardOptions()
        let original = try await renderer.render(content, options: options)
        #expect(original.sizes[.logo] == 100)
        options.sizes[.logo] = 150
        let enlarged = try await renderer.render(content, options: options)
        let bounds = try #require(enlarged.rects[.logo])
        #expect(bounds.height == 90)
        #expect(enlarged.sizes[.logo] == 150)
        let (_, layers) = try await renderer.renderLayers(content, options: options)
        let logo = try #require(layers.first { $0.name == "Logo" })
        let x = Int(bounds.minX) * CardRenderer.exportScale
        let y = (Int(bounds.minY) + 45) * CardRenderer.exportScale
        func sample(_ image: CGImage, _ dx: Int) throws -> NSColor {
            let bitmap = NSBitmapImageRep(cgImage: image)
            return try #require(bitmap.colorAt(x: x + dx * CardRenderer.exportScale, y: y))
        }
        let png = try #require(ImageTools.cgImage(from: enlarged.png))
        #expect(try sample(enlarged.image, 150).redComponent < 0.5)
        #expect(try sample(png, 150).redComponent < 0.5)
        #expect(try sample(logo.image, 150).alphaComponent > 0.9)
        #expect(try sample(logo.image, 175).alphaComponent == 0)
        options.sizes[.logo] = 50
        let smaller = try await renderer.render(content, options: options)
        #expect(smaller.rects[.logo]?.height == 30)
        options.sizes[.logo] = nil
        let reset = try await renderer.render(content, options: options)
        #expect(reset.rects[.logo] == original.rects[.logo])
    }

    @MainActor @Test func shadowFollowsSeparatedLogoMarks() async throws {
        _ = NSApplication.shared
        // Two marks separated by a wide, fully transparent gap.
        let ctx = try #require(CGContext(data: nil, width: 120, height: 60, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 30, height: 60))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 90, y: 0, width: 30, height: 60))
        var content = CardContent()
        let logo = try #require(ctx.makeImage())
        content.logo = ImageTools.pngData(logo)
        content.headline = "Logo test"
        let renderer = CardRenderer()
        var options = CardOptions()
        let plain = try await renderer.render(content, options: options)
        let bounds = try #require(plain.rects[.logo])
        options.logoShadow = true
        let shaded = try await renderer.render(content, options: options)
        #expect(shaded.rects[.logo] == bounds)
        let (_, layers) = try await renderer.renderLayers(content, options: options)
        let layer = try #require(layers.first { $0.name == "Logo" })

        // Sample just beneath the artwork and the gap at the same height.
        func sample(_ image: CGImage, _ x: Int) throws -> NSColor {
            let scale = CardRenderer.exportScale
            let bitmap = NSBitmapImageRep(cgImage: image)
            return try #require(bitmap.colorAt(x: (Int(bounds.minX) + x) * scale,
                                               y: (Int(bounds.maxY) + 2) * scale))
        }
        let png = try #require(ImageTools.cgImage(from: shaded.png))
        let bitmap = NSBitmapImageRep(cgImage: png)
        func intensity(_ dx: Int, _ dy: Int) throws -> CGFloat {
            let scale = CardRenderer.exportScale
            let x = (Int(bounds.minX) + dx) * scale
            let y = (Int(bounds.minY) + dy) * scale
            return try #require(bitmap.colorAt(x: x, y: y)).redComponent
        }
        #expect(try intensity(15, 30) > 0.98)
        for (x, y) in [(15, -1), (-1, 30), (30, 30), (15, 60)] {
            #expect(try intensity(x, y) < 0.8)
        }
        let before = try sample(plain.image, 15)
        let after = try sample(png, 15)
        #expect(after.redComponent < before.redComponent)
        #expect(try sample(png, 60).redComponent == before.redComponent)
        #expect(try sample(layer.image, 15).alphaComponent > 0)
        #expect(try sample(layer.image, 60).alphaComponent == 0)

        // Switch themes on the same card and verify both the PNG and isolated PSD artwork.
        options.theme = .dark
        let dark = try await renderer.render(content, options: options)
        let darkPNG = try #require(ImageTools.cgImage(from: dark.png))
        let gap = try sample(darkPNG, 60)
        #expect(try sample(darkPNG, 105).redComponent > gap.redComponent)
        let (_, darkLayers) = try await renderer.renderLayers(content, options: options)
        let darkLogo = try #require(darkLayers.first { $0.name == "Logo" })
        let shadow = try sample(darkLogo.image, 105)
        #expect(shadow.alphaComponent > 0)
        #expect(shadow.redComponent > 0.95 && shadow.greenComponent > 0.95 && shadow.blueComponent > 0.95)
        #expect(try sample(darkLogo.image, 60).alphaComponent == 0)
    }

    @Test func whiteLogoKeepsItsColorWhenShadowed() throws {
        let ctx = try #require(CGContext(data: nil, width: 120, height: 60, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 10, y: 10, width: 100, height: 40))
        var card = PreparedCard(article: Article())
        let image = try #require(ctx.makeImage())
        card.logoForDark = ImageTools.pngData(image)
        var options = CardOptions()
        options.logoShadow = true
        #expect(card.content(options).content.logo == card.logoForDark)
        options.colors = ["card-bg": 0x121212]
        #expect(!options.hasLightBackground)
        options.theme = .dark
        options.colors = ["card-bg": 0xfffcf5]
        #expect(options.hasLightBackground)
    }
}
