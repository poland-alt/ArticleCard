import AppKit
import Testing
@testable import ArticleCardCore

struct NewsprintTests {
    @Test func paperIsOptInAndSavedWithStyle() throws {
        var options = CardOptions()
        let clean = try CardRenderer.html(CardContent(), options: options)
        #expect(!clean.contains("data:image/png"))
        #expect(options.treatment == .none)
        for treatment in CardTreatment.allCases {
            options.treatment = treatment
            let saved = try JSONEncoder().encode(options)
            #expect(try JSONDecoder().decode(CardOptions.self, from: saved).treatment == treatment)
        }
        let data = try JSONEncoder().encode(CardOptions())
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy["tornPaper"] = true
        options = try JSONDecoder().decode(CardOptions.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(options.treatment == .torn)
        options.treatment = .none
        #expect(options == CardOptions())
    }

    @MainActor @Test func notebookAndPhotocopyPhotos() async throws {
        _ = NSApplication.shared
        let renderer = CardRenderer()
        var options = CardOptions()
        var content = CardContent()
        content.headline = "The waterfront reopens"
        let ctx = try #require(CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        content.image = ImageTools.pngData(try #require(ctx.makeImage()))
        options.showImage = true
        for treatment in [CardTreatment.notebook, .photocopy] {
            options.treatment = treatment
            for shape in CardShape.allCases {
                options.cardShape = shape
                let frame = try await renderer.preview(content, options: options)
                let photo = try #require(frame.rects[.image])
                #expect(frame.cardRect.contains(photo))
                let bitmap = NSBitmapImageRep(cgImage: frame.image)
                let color = try #require(bitmap.colorAt(x: Int(photo.midX), y: Int(photo.midY)))
                #expect(color.alphaComponent == 1)
                if treatment == .photocopy {
                    #expect(abs(color.redComponent - color.greenComponent) < 0.02)
                    #expect(color.greenComponent < 0.9)
                } else {
                    #expect(color.redComponent - color.greenComponent > 0.5)
                }
            }
        }
    }

    @MainActor @Test func tornPhotoFitsInsidePadding() async throws {
        _ = NSApplication.shared
        let renderer = CardRenderer()
        var content = CardContent()
        content.headline = "A New Chapter for the Old Riverfront"
        content.publicationName = "City Ledger"
        content.subhead = "The new waterfront library will open this spring."
        content.byline = "By Alex Smith"
        content.image = LibraryTests().samplePNG(width: 400, height: 500)
        content.credit = "City Archives"
        var options = CardOptions()
        options.treatment = .torn
        options.showImage = true
        options.theme = .dark
        for shape in CardShape.allCases {
            options.cardShape = shape
            let frame = try await renderer.preview(content, options: options)
            let photo = try #require(frame.rects[.image])
            let credit = try #require(frame.rects[.credit])
            let safe = frame.cardRect.insetBy(dx: 80, dy: 70)
            #expect(safe.contains(photo) && safe.contains(credit))
            #expect(!frame.headlineTruncated && !frame.droppedSubhead)
        }
    }

    @MainActor @Test func tornFramesAndLayers() async throws {
        _ = NSApplication.shared
        let renderer = CardRenderer()
        var options = CardOptions()
        var content = CardContent()
        content.headline = "The city’s newest park opens today"
        content.subhead = "A riverside walk links two neighborhoods."
        options.treatment = .torn
        func alpha(_ image: CGImage, _ x: Int, _ y: Int) throws -> UInt8 {
            let pixel = try #require(image.cropping(to: CGRect(x:x,y:y,width:1,height:1)))
            return try #require(RGBABitmap(pixel)?.pixels.last)
        }
        for shape in CardShape.allCases {
            options.cardShape = shape
            let frame = try await renderer.preview(content, options: options)
            #expect(try alpha(frame.image, 0, 0) == 0)
            #expect(try alpha(frame.image, frame.image.width / 2, frame.image.height / 2) == 255)
            let output = try await renderer.render(content, options: options)
            let png = try #require(ImageTools.cgImage(from: output.png))
            #expect(try alpha(png, 0, 0) == 0)
            let x = Int(output.cardRect.minX) * CardRenderer.exportScale
            let y = Int(output.cardRect.midY) * CardRenderer.exportScale
            #expect(try alpha(png, x, y) < 255)
            #expect(try alpha(png, x + 150, y) == 255)
            #expect(frame.rects == output.rects)
        }
        let (_, layers) = try await renderer.renderLayers(content, options: options)
        let paper = try #require(layers.first { $0.name == "Card background" })
        let headline = try #require(layers.first { $0.name == "Headline" })
        let x = paper.image.width / 2, y = paper.image.height / 4
        let paperAlpha = try alpha(paper.image, x, y)
        #expect(paperAlpha == 255)
        #expect(try alpha(headline.image, x, y) == 0)
        let bounds = RGBABitmap(headline.image)?.opaqueBounds()
        let ink = try #require(bounds)
        #expect(ink.width > 100 && ink.height < headline.image.height / 2)
        options.treatment = .none
        let clean = try await renderer.preview(content, options: options)
        #expect(try alpha(clean.image, Int(clean.cardRect.minX) + 1, Int(clean.cardRect.midY)) == 255)
    }
}
