import Foundation

/// Base values for automatic sizing. The theme supplies the background.
public enum StandardStyle: String, CaseIterable, Codable, Sendable {
    case traditional = "Traditional", modern = "Modern", literary = "Literary", bulletin = "Bulletin"

    /// Ordered by emphasis so a saved choice stays legible in either theme.
    public enum Ink: String, CaseIterable, Codable, Sendable {
        case strongest, strong, medium, soft, muted

        public func rgb(_ theme: CardTheme) -> UInt32 {
            switch self {
            case .strongest: return theme == .light ? 0x000000 : 0xffffff
            case .strong: return theme == .light ? 0x161616 : 0xf4f4f4
            case .medium: return theme == .light ? 0x363636 : 0xdadada
            case .soft: return theme == .light ? 0x505050 : 0xbfbfbf
            case .muted: return theme == .light ? 0x696969 : 0xa5a5a5
            }
        }
    }

    public struct Design: Sendable {
        public let headline: ResolvedFont
        public let body: ResolvedFont
        public let previewFace: String
        public private(set) var subheadFace: ResolvedFont? = nil
        let maxSize: Int
        let photoMax: Int
        let subhead: Int
        let meta: Int
        let credit: Int
        let leading: String
        let tracking: String
        let spacing: Int
        let headlineInk: Ink
        let subheadInk: Ink
    }

    public var design: Design {
        func face(_ family: String, _ weight: Int) -> ResolvedFont {
            ResolvedFont(wanted: "", family: family, weight: weight, match: .system)
        }
        switch self {
        case .traditional:
            return Design(headline: face("Charter", 700), body: face("Helvetica Neue", 400),
                          previewFace: "Charter-Bold", maxSize: 90, photoMax: 66,
                          subhead: 33, meta: 25, credit: 19, leading: "1.08", tracking: "-0.012em",
                          spacing: 20, headlineInk: .strong, subheadInk: .medium)
        case .modern:
            return Design(headline: face("Avenir Next", 600), body: face("Avenir Next", 400),
                          previewFace: "AvenirNext-DemiBold", maxSize: 86, photoMax: 62,
                          subhead: 33, meta: 25, credit: 19, leading: "1.11", tracking: "-0.022em",
                          spacing: 22, headlineInk: .strong, subheadInk: .medium)
        case .literary:
            return Design(headline: face("Baskerville", 400), body: face("Gill Sans", 400),
                          previewFace: "Baskerville",
                          subheadFace: ResolvedFont(wanted: "", family: "Baskerville", weight: 400,
                                                    italic: true, match: .system),
                          maxSize: 100, photoMax: 72,
                          subhead: 42, meta: 27, credit: 21, leading: "1.08", tracking: "-0.008em",
                          spacing: 20, headlineInk: .strongest, subheadInk: .strong)
        case .bulletin:
            return Design(headline: face("Avenir Next Condensed", 700), body: face("Helvetica Neue", 400),
                          previewFace: "AvenirNextCondensed-Bold", maxSize: 94, photoMax: 68,
                          subhead: 32, meta: 25, credit: 19, leading: "1.06", tracking: "-0.008em",
                          spacing: 16, headlineInk: .strongest, subheadInk: .soft)
        }
    }
}
