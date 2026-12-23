import AppKit

/// An article with everything needed to draw its card in either theme.
public struct PreparedCard: Sendable {
    public var article: Article
    /// The saved library entry for this publication, if there is one.
    public var publication: Publication?
    /// Logo for the light card (dark artwork) and for the dark card (light artwork).
    public var logoForLight: Data?
    public var logoForDark: Data?
    /// A logo pulled from the page on this run and not yet saved.
    public var freshLogo: ResolvedLogo?
    /// A local selection belongs to this card only. Keep library and fetched logos intact.
    public var customLogo: ResolvedLogo?
    public var useCustomLogo = false
    public var image: Data?
    public var imageNote: String = ""
    public var headlineFont = ResolvedFont(wanted: "", family: "Georgia", weight: 700, match: .system)
    public var bylineFont: ResolvedFont?
    public var dateFont: ResolvedFont?
    public var creditFont: ResolvedFont?
    public var bodyFont = ResolvedFont(wanted: "", family: "Helvetica Neue", weight: 400, match: .system)
    /// Fonts were matched on this run and are not in the library yet.
    public var fontsAreFresh = false
    public var aiProvider: String?

    public init(article: Article) { self.article = article }

    public var fontDiagnostics: String {
        let f = article.fonts
        func report(_ label: String, _ face: ResolvedFont?) -> String {
            guard let face else {
                return "\(label)\nNo separate font detected. Uses the text family \(bodyFont.family)."
            }
            return ([label] + face.diagnostics + ["Selected  \(face.faceLabel)"]).joined(separator: "\n")
        }
        var sections = [report(f.headlineFromBody == true ? "Headline (from body text)" : "Headline", headlineFont),
                        report(f.subheadFromBody == true ? "Subhead (from body text)" : "Subhead", bodyFont)]
        if !article.byline.isEmpty { sections.append(report("Byline", bylineFont)) }
        if !article.date.isEmpty { sections.append(report("Date", dateFont)) }
        if !article.credit.isEmpty { sections.append(report("Photo credit", creditFont)) }
        return sections.joined(separator: "\n\n")
    }

    public var hasUnsavedLibraryData: Bool { freshLogo != nil || fontsAreFresh }

    /// What the renderer should draw for these options, plus anything worth warning about.
    public func content(_ options: CardOptions) -> (content: CardContent, warnings: [String]) {
        var c = CardContent()
        var warnings: [String] = []
        c.headline = article.headline
        c.subhead = article.subhead
        c.byline = article.byline
        c.date = article.date
        c.credit = article.credit
        c.publicationName = article.publicationName
        c.image = image
        let design = options.standardDesign
        c.headlineFont = design?.headline ?? headlineFont
        c.bodyFont = design?.body ?? bodyFont
        if !options.editorial {
            c.bylineFont = bylineFont
            c.dateFont = dateFont
            c.creditFont = creditFont
        }
        if useCustomLogo, let customLogo {
            c.logo = customLogo.png
            return (c, warnings)
        }
        switch options.theme {
        case .light:
            c.logo = logoForLight
            if logoForLight == nil, let light = logoForDark {
                // With the shadow enabled, keep the original white artwork.
                if options.logoShadow {
                    c.logo = light
                } else if let dark = ImageTools.recoloured(light, red: 0x12, green: 0x12, blue: 0x12) {
                    c.logo = dark
                    warnings.append("Only a white logo is available, so it was repainted dark for the light card.")
                } else {
                    c.logo = light
                    warnings.append("Only a light logo is available, so it may be hard to read on the light card. Add a dark logo or switch to the dark theme.")
                }
            }
        case .dark:
            c.logo = logoForDark ?? logoForLight
            if logoForDark == nil, let dark = logoForLight {
                if lightLogoIsNeutral {
                    // Coloured logos, or logos with their own background, are used as they are.
                } else if let light = ImageTools.recoloured(dark, red: 0xF4, green: 0xF4, blue: 0xF4) {
                    c.logo = light
                    warnings.append("No light logo is saved for the dark card, so the logo was repainted white.")
                } else {
                    warnings.append("No light logo is saved for the dark card, so the logo may be hard to read.")
                }
            }
        }
        if c.logo == nil { warnings.append("No logo found. The publication name is shown instead.") }
        return (c, warnings)
    }

    /// Coloured logos and logos with their own background work on either card.
    var lightLogoIsNeutral: Bool = false
}

/// Runs the stages in order: fetch, extract, resolve logo and fonts, fetch the image.
/// Views call this and never fetch or parse anything themselves.
@MainActor
public final class CardPipeline {
    public let library: LogoLibrary
    public let renderer = CardRenderer()
    public let fonts: FontResolver
    /// Set to use the optional AI fallback for fields the extraction left empty.
    public var aiFallback: AIFallback?

    static let maxImageBytes = 15_000_000

    public init(library: LogoLibrary = LogoLibrary()) {
        self.library = library
        self.fonts = FontResolver(cacheFolder: library.fontsFolder)
    }

    /// Accepts what a person might paste: trims it and adds https:// when missing.
    public nonisolated static func parseLink(_ text: String) -> URL? {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.contains(" "), t.count < 4000 else { return nil }
        if !t.contains("://") { t = "https://" + t }
        guard let url = URL(string: t), HostSafety.looksAcceptable(url) else { return nil }
        return url
    }

    // MARK: - Stages

    public func fetch(_ url: URL) async throws -> Article {
        let fetcher = PageFetcher()
        let page = try await fetcher.fetch(url)
        return withExtendedLifetime(fetcher) { MetadataExtractor.extract(page) }
    }

    /// Fetches and prepares a card for a link.
    public func prepare(_ url: URL, ignoreSavedLogo: Bool = false) async throws -> PreparedCard {
        var article = try await fetch(url)
        var provider: String?
        if let aiFallback { provider = await aiFallback.fillMissing(&article) }
        var card = await prepare(article, ignoreSavedLogo: ignoreSavedLogo)
        card.aiProvider = provider
        return card
    }

    /// A blank card for typing the fields in by hand. A saved logo and fonts still apply.
    public func prepareManual(link: URL?, domain: String? = nil) async -> PreparedCard {
        var article = Article()
        article.url = link
        article.domain = domain.map(Domain.normalise) ?? link.map(Domain.normalise) ?? ""
        article.publicationName = library.publication(for: article.domain)?.name ?? article.domain
        return await prepare(article)
    }

    /// Resolves logo, fonts and image for an article that has already been extracted.
    public func prepare(_ article: Article, ignoreSavedLogo: Bool = false) async -> PreparedCard {
        var card = PreparedCard(article: article)
        let saved = library.publication(for: article.domain)
        card.publication = saved
        if let saved, article.publicationName.isEmpty || article.publicationName == article.domain {
            card.article.publicationName = saved.name
        }

        // Logo: the library first, the page only when nothing is saved.
        if let saved, !ignoreSavedLogo, saved.file != nil || saved.fileDark != nil {
            card.logoForLight = library.logoData(saved, dark: false)
            card.logoForDark = library.logoData(saved, dark: true)
            if let light = card.logoForLight, let image = ImageTools.cgImage(from: light) {
                card.lightLogoIsNeutral = ImageTools.tone(of: image) == .neutral
            }
        } else if let logo = await LogoResolver.resolve(article.logoCandidates, referer: article.url) {
            card.apply(logo)
        }

        // Fonts: the saved choice first, then a match for what the page uses.
        let f = article.fonts
        // A saved family can span many styles. Prefer the current article's actual face.
        let manual = f.headlineFamilies.isEmpty
        card.headlineFont = await fonts.resolve(wanted: f.headlineFamilies,
            weight: manual ? saved?.headlineWeight ?? f.headlineWeight : f.headlineWeight,
            italic: manual ? saved?.headlineItalic ?? f.headlineItalic : f.headlineItalic,
            saved: saved?.headlineFont, role: .headline)
        card.bodyFont = await fonts.resolve(wanted: f.bodyFamilies,
            weight: f.bodyFamilies.isEmpty ? saved?.bodyWeight ?? f.bodyWeight : f.bodyWeight,
            italic: f.bodyItalic ?? false, saved: saved?.bodyFont, role: .body)
        func secondary(_ face: PageSnapshot.Font?) async -> ResolvedFont? {
            guard let face, !face.family.isEmpty else { return nil }
            return await fonts.resolve(wanted: MetadataExtractor.families(face.family),
                weight: MetadataExtractor.weight(face.weight, fallback: 400),
                italic: MetadataExtractor.isSlanted(face.style), saved: nil, role: .body)
        }
        if !article.byline.isEmpty { card.bylineFont = await secondary(f.byline) }
        if !article.date.isEmpty { card.dateFont = await secondary(f.date) }
        if !article.credit.isEmpty { card.creditFont = await secondary(f.credit) }
        card.fontsAreFresh = saved?.headlineFont == nil && !(f.headlineFamilies.isEmpty && f.bodyFamilies.isEmpty)

        // Image: fetched for the preview, never saved to the library.
        if let imageURL = article.imageURL {
            if let data = await Self.downloadImage(imageURL, referer: article.url) {
                card.image = data
            } else {
                card.imageNote = "The article image could not be downloaded."
            }
        } else {
            card.imageNote = "This article has no image."
        }
        return card
    }

    static func downloadImage(_ url: URL, referer: URL?) async -> Data? {
        guard let (data, _) = try? await SafeDownloader.shared.data(from: url, maxBytes: maxImageBytes, referer: referer),
              let type = ImageTools.sniffType(data), type != "image/svg+xml", type != "image/x-icon",
              let image = ImageTools.cgImage(from: data), image.width >= 200, image.height >= 100 else { return nil }
        // Re-encode at a sensible size: smaller, and nothing but pixels survives.
        return ImageTools.jpegData(ImageTools.fitted(image, maxSide: 2800), quality: 0.92)
    }

    // MARK: - Library

    /// Points a card at whatever the library now holds for its publication.
    public func useSavedLogo(_ card: inout PreparedCard) {
        card.publication = library.publication(for: card.article.domain)
        card.freshLogo = nil
        card.logoForLight = card.publication.flatMap { library.logoData($0, dark: false) }
        card.logoForDark = card.publication.flatMap { library.logoData($0, dark: true) }
        card.lightLogoIsNeutral = card.logoForLight.flatMap(ImageTools.cgImage(from:)).map { ImageTools.tone(of: $0) == .neutral } ?? false
    }

    /// Saves the freshly pulled logo and matched fonts for this publication.
    @discardableResult
    public func saveToLibrary(_ card: inout PreparedCard) throws -> Publication {
        let entry = try library.save(domain: card.article.domain, name: card.article.publicationName, logo: card.freshLogo,
                                     headlineFont: card.headlineFont, bodyFont: card.bodyFont)
        card.publication = entry
        card.freshLogo = nil
        card.fontsAreFresh = false
        return entry
    }

    // MARK: - Output

    public func render(_ card: PreparedCard, options: CardOptions) async throws -> (output: CardRenderer.Output, warnings: [String]) {
        let (content, warnings) = card.content(options)
        return (try await renderer.render(content, options: options), warnings)
    }

    public func psd(_ card: PreparedCard, options: CardOptions) async throws -> Data {
        let (content, _) = card.content(options)
        let (composite, layers) = try await renderer.renderLayers(content, options: options)
        return try PSDExporter.data(composite: composite, layers: layers)
    }

    /// "nytimes-senate-passes-sweeping-budget-bill" (+ "-dark" for the dark card).
    public nonisolated static func fileName(for article: Article, options: CardOptions) -> String {
        let words = MetadataExtractor.fold(article.headline).split(separator: " ").prefix(7).joined(separator: "-")
        let site = article.domain.split(separator: ".").first.map(String.init) ?? "card"
        var name = [site, words].filter { !$0.isEmpty }.joined(separator: "-")
        if name.isEmpty { name = "article-card" }
        // A card that is not 16:9 says so in its name, so both versions can sit in one folder.
        let shaped = options.cardShape != .wide ? "-\(options.cardShape.rawValue)" : ""
        return String(name.prefix(80)) + shaped + (options.theme == .dark ? "-dark" : "")
    }
}

extension PreparedCard {
    /// Uses a freshly pulled logo for this card without saving it.
    public mutating func apply(_ logo: ResolvedLogo) {
        freshLogo = logo
        logoForLight = nil
        logoForDark = nil
        lightLogoIsNeutral = false
        switch logo.tone {
        case .light: logoForDark = logo.png
        case .dark: logoForLight = logo.png
        case .neutral:
            logoForLight = logo.png
            lightLogoIsNeutral = true
        }
    }
}

public enum PNGExporter {
    public static func write(_ output: CardRenderer.Output, to url: URL) throws {
        try output.png.write(to: url, options: .atomic)
    }
}
