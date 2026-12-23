import Foundation
import CoreGraphics

/// Pulls logo candidates found on a page and picks the best one.
public enum LogoResolver {
    public static let maxDownloadBytes = 3_000_000
    static let allowedTypes: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp", "image/svg+xml", "image/x-icon", "image/avif"]

    /// Vector first, then the largest proper logo image, with site icons as the last resort.
    public static func resolve(_ candidates: [LogoCandidate], referer: URL?) async -> ResolvedLogo? {
        // 1. Vector: inline SVG from the header, or an .svg file.
        let vectors = candidates.filter { $0.kind == .inlineSVG || $0.url?.pathExtension.lowercased() == "svg" }
            .filter { $0.kind != .touchIcon && $0.kind != .favicon }
            .sorted { $0.width > $1.width }
        for candidate in vectors.prefix(3) {
            if let logo = await load(candidate, referer: referer), logo.isVector { return logo }
        }
        // 2. Proper logo images, largest first.  3. Touch icons.  4. Favicon.
        for kinds in [[LogoCandidate.Kind.jsonLD, .headerImage], [.touchIcon], [.favicon]] {
            var best: (logo: ResolvedLogo, area: Int)?
            for candidate in candidates.filter({ kinds.contains($0.kind) }).prefix(4) {
                guard let logo = await load(candidate, referer: referer), let image = ImageTools.cgImage(from: logo.png) else { continue }
                let area = image.width * image.height
                if kinds == [.favicon] && max(image.width, image.height) < 32 { continue }
                if best == nil || area > best!.area { best = (logo, area) }
            }
            if let best { return best.logo }
        }
        return nil
    }

    /// Every usable candidate, for the "repull" chooser.
    public static func all(_ candidates: [LogoCandidate], referer: URL?) async -> [ResolvedLogo] {
        var out: [ResolvedLogo] = []
        for candidate in candidates.prefix(10) {
            if let logo = await load(candidate, referer: referer), !out.contains(where: { $0.png == logo.png }) { out.append(logo) }
        }
        return out
    }

    static func load(_ candidate: LogoCandidate, referer: URL?) async -> ResolvedLogo? {
        let label: String
        switch candidate.kind {
        case .inlineSVG: label = "site header (vector)"
        case .headerImage: label = "site header image"
        case .jsonLD: label = "publisher logo in page data"
        case .touchIcon: label = "home-screen icon"
        case .favicon: label = "favicon"
        }
        if let svg = candidate.svg, !svg.isEmpty {
            return await prepare(Data(svg.utf8), sourceURL: referer?.absoluteString ?? "", label: label)
        }
        guard let url = candidate.url,
              let (data, _) = try? await SafeDownloader.shared.data(from: url, maxBytes: maxDownloadBytes, referer: referer) else { return nil }
        return await prepare(data, sourceURL: url.absoluteString, label: label)
    }

    /// Type-checks the bytes, flattens SVG to a bitmap, trims empty margins and re-encodes as PNG.
    /// Whatever came in, only a plain PNG the app drew itself comes out.
    public static func prepare(_ data: Data, sourceURL: String, label: String) async -> ResolvedLogo? {
        guard data.count <= maxDownloadBytes, let type = ImageTools.sniffType(data), allowedTypes.contains(type) else { return nil }
        var image: CGImage?
        let isVector = type == "image/svg+xml"
        if isVector {
            guard let clean = sanitiseSVG(data) else { return nil }
            // WebKit draws it as the site did; CoreSVG is the fallback.
            image = await SVGRasteriser.image(from: clean)
            if image == nil { image = ImageTools.rasteriseSVG(clean) }
        } else {
            image = ImageTools.cgImage(from: data)
        }
        guard var image, image.width >= 16, image.height >= 8, image.width <= 8000, image.height <= 8000 else { return nil }
        image = ImageTools.fitted(ImageTools.trimmed(image), maxSide: 1600)
        guard let png = ImageTools.pngData(image), png.count <= LogoLibrary.maxLogoBytes else { return nil }
        return ResolvedLogo(png: png, tone: ImageTools.tone(of: image), sourceURL: sourceURL, sourceLabel: label, isVector: isVector)
    }

    /// Removes scripts, event handlers and anything that points outside the file.
    static func sanitiseSVG(_ data: Data) -> Data? {
        guard var text = String(data: data, encoding: .utf8) else { return nil }
        let removals = [
            #"<!DOCTYPE[\s\S]*?(\]\s*>|>)"#,
            #"<!ENTITY[\s\S]*?>"#,
            #"<\?xml-stylesheet[\s\S]*?\?>"#,
            #"<script[\s\S]*?</script\s*>"#, #"<script[^>]*/>"#,
            #"<foreignObject[\s\S]*?</foreignObject\s*>"#,
            #"<(iframe|object|embed|audio|video|image)\b[\s\S]*?(</\1\s*>|/>)"#,
            #"\son[a-zA-Z]+\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)"#,
            #"\s(xlink:href|href)\s*=\s*("(?!#)[^"]*"|'(?!#)[^']*')"#,
            #"@import[^;]*;"#,
            #"url\(\s*['"]?(?!#)[^)]*\)"#,
        ]
        for pattern in removals {
            text = text.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        guard text.range(of: "<svg", options: .caseInsensitive) != nil,
              text.range(of: "<script", options: .caseInsensitive) == nil,
              text.range(of: "javascript:", options: .caseInsensitive) == nil else { return nil }
        return Data(text.utf8)
    }
}
