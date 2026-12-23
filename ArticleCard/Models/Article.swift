import Foundation

/// Everything the extractor learned about one article. All text is plain text.
public struct Article: Codable, Equatable, Sendable {
    public var url: URL?
    /// Normalised publication domain, e.g. `nytimes.com`.
    public var domain: String = ""
    public var publicationName: String = ""
    public var headline: String = ""
    public var subhead: String = ""
    public var byline: String = ""
    public var date: String = ""
    public var imageURL: URL?
    public var credit: String = ""
    public var fonts = DetectedFonts()
    public var logoCandidates: [LogoCandidate] = []
    /// Names of fields an AI step filled in (`headline`, `subhead`, `byline`, `date`).
    public var aiFilled: Set<String> = []
    /// Trimmed top of the article text, kept only for the optional AI fallback.
    public var leadText: String = ""

    public init() {}

    public static let fieldNames = ["headline", "subhead", "byline", "date"]

    public func value(of field: String) -> String {
        switch field {
        case "headline": return headline
        case "subhead": return subhead
        case "byline": return byline
        case "date": return date
        default: return ""
        }
    }

    public mutating func set(_ field: String, to value: String) {
        switch field {
        case "headline": headline = value
        case "subhead": subhead = value
        case "byline": byline = value
        case "date": date = value
        default: break
        }
    }
}

/// Fonts read from the live page with `getComputedStyle`.
public struct DetectedFonts: Codable, Equatable, Sendable {
    public var headlineFromBody: Bool?
    public var subheadFromBody: Bool?
    public var headlineFamilies: [String] = []
    public var headlineWeight: Int = 700
    public var headlineItalic: Bool = false
    public var bodyFamilies: [String] = []
    public var bodyWeight: Int = 400
    public var bodyItalic: Bool?
    public var byline: PageSnapshot.Font?
    public var date: PageSnapshot.Font?
    public var credit: PageSnapshot.Font?
    public init() {}
}

public struct LogoCandidate: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case jsonLD, inlineSVG, headerImage, touchIcon, favicon
    }
    public var kind: Kind
    public var url: URL?
    /// Serialised inline SVG markup, for `inlineSVG` candidates.
    public var svg: String?
    public var width: Double = 0
    public var height: Double = 0

    public init(kind: Kind, url: URL? = nil, svg: String? = nil, width: Double = 0, height: Double = 0) {
        self.kind = kind
        self.url = url
        self.svg = svg
        self.width = width
        self.height = height
    }
}
