import AppKit
import Testing
@testable import ArticleCardCore

struct FontWeightTests {
    @MainActor @Test func usesOnlyRealBoldFaces() async throws {
        _ = NSApplication.shared
        let renderer = CardRenderer()
        var content = CardContent()
        content.headline = "A headline with real type"
        // Expose just one face to WebKit, even on Macs with the full family installed.
        func fontData(_ name: String) throws -> String {
            let font = try #require(NSFont(name: name, size: 16))
            let url = try #require(font.fontDescriptor.object(forKey: NSFontDescriptor.AttributeName(kCTFontURLAttribute as String)) as? URL)
            return try Data(contentsOf: url).base64EncodedString()
        }
        content.headlineFont.family = "RegularOnly"
        content.headlineFont.css = """
        @font-face { font-family: "RegularOnly"; src: url("data:font/ttf;base64,\(try fontData("Georgia"))"); font-weight: 400; }
        """

        func pixels(_ weight: Int) async throws -> Data {
            content.headlineFont.weight = weight
            let output = try await renderer.render(content, options: CardOptions())
            return try #require(output.image.dataProvider?.data as Data?)
        }

        let regular = try await pixels(400)
        let missingBold = try await pixels(700)
        #expect(regular.elementsEqual(missingBold))

        let regularCSS = content.headlineFont.css
        content.headlineFont.css += "h1 { font-synthesis: weight; }"
        let syntheticBold = try await pixels(700)
        #expect(!regular.elementsEqual(syntheticBold))

        content.headlineFont.css = regularCSS + """
        @font-face { font-family: "RegularOnly"; src: url("data:font/ttf;base64,\(try fontData("Georgia-Bold"))"); font-weight: 700; }
        """
        let realBold = try await pixels(700)
        #expect(!regular.elementsEqual(realBold))

        content.headlineFont.css = regularCSS
        content.headlineFont.italic = true
        let missingItalic = try await pixels(400)
        #expect(regular.elementsEqual(missingItalic))
        content.headlineFont.css += """
        @font-face { font-family: "RegularOnly"; src: url("data:font/ttf;base64,\(try fontData("Georgia-Italic"))"); font-style: italic; font-weight: 400; }
        """
        let realItalic = try await pixels(400)
        #expect(!regular.elementsEqual(realItalic))
    }
}
