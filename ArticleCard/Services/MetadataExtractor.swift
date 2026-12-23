import Foundation

/// Turns the raw facts read from a page into a clean `Article`.
///
/// For each field the sources are tried in this order and the first good value wins:
/// JSON-LD structured data, then Open Graph and meta tags, then the visible page.
public enum MetadataExtractor {

    public static func extract(_ page: PageSnapshot, timeZone: TimeZone = .current) -> Article {
        var article = Article()
        let url = URL(string: page.url)
        article.url = url
        article.domain = url.map(Domain.normalise) ?? ""
        article.leadText = page.leadText

        let nodes = jsonLDNodes(page.jsonLD)
        let story = articleNode(in: nodes)
        let meta = { (key: String) -> String in page.meta[key]?.first ?? "" }

        // Publication name
        let publisher = story.flatMap { firstObject($0["publisher"], nodes: nodes) }
        let siteNode = nodes.first { types($0).contains("WebSite") || types($0).contains("NewsMediaOrganization") }
        article.publicationName = firstNonEmpty([
            string(publisher?["name"]),
            meta("og:site_name"),
            meta("application-name"),
            string(siteNode?["name"]),
            siteNameFromTitle(page.title),
            article.domain,
        ])
        if article.publicationName.hasPrefix("the ") { article.publicationName = "The " + article.publicationName.dropFirst(4) }

        // Headline
        let rawHeadline = firstNonEmpty([string(story?["headline"]), meta("og:title"), meta("twitter:title"), page.h1, page.title])
        article.headline = cleanHeadline(rawHeadline, siteNames: [article.publicationName, meta("og:site_name"), article.domain])

        // Subhead
        let subhead = firstNonEmpty([
            string(story?["description"]),
            string(story?["alternativeHeadline"]),
            meta("og:description"),
            meta("description"),
            meta("twitter:description"),
            page.deck,
        ].map { repeats($0, article.headline) ? "" : $0 })
        article.subhead = tidy(subhead)

        // Byline
        var names = authorNames(story?["author"], nodes: nodes)
        if names.isEmpty { names = authorNames(story?["creator"], nodes: nodes) }
        if names.isEmpty {
            let tags = (page.meta["author"] ?? []) + (page.meta["article:author"] ?? []) + (page.meta["parsely-author"] ?? [])
                + (page.meta["sailthru.author"] ?? []) + (page.meta["byl"] ?? []) + (page.meta["dc.creator"] ?? [])
            names = unique(tags.flatMap(splitNames).filter(isName))
        }
        if names.isEmpty {
            // Linked names are the cleanest, unless the links miss someone the text names.
            let linked = unique(page.bylineNames.map(tidy).filter(isName))
            let written = unique(splitNames(page.bylineText).filter(isName))
            names = written.count > linked.count ? written : linked
        }
        article.byline = byline(names)
        // "The Case for Reparations by Ta-Nehisi Coates" -> "The Case for Reparations"
        if let first = names.first, article.headline.lowercased().hasSuffix(" by " + first.lowercased()),
           article.headline.count > first.count + 12 {
            article.headline = tidy(String(article.headline.dropLast(first.count + 4)))
        }

        // Date: the publish date, never the updated date.
        let rawDate = firstNonEmpty([
            string(story?["datePublished"]),
            meta("article:published_time"),
            meta("parsely-pub-date"),
            meta("sailthru.date"),
            meta("date"),
            meta("dc.date"),
            meta("pubdate"),
            page.timeDatetime,
            page.timeText,
        ])
        article.date = formatDate(rawDate, timeZone: timeZone) ?? ""

        // Lead image: the figure in the article first, then JSON-LD, then og:image.
        let ldImage = imageInfo(story?["image"], nodes: nodes)
        let imageText = firstNonEmpty([page.imageURL, ldImage.url, meta("og:image"), meta("twitter:image")])
        if let u = URL(string: imageText, relativeTo: url)?.absoluteURL, HostSafety.looksAcceptable(u) { article.imageURL = u }
        article.credit = cleanCredit(firstNonEmpty([page.imageCredit, ldImage.credit, creditFromCaption(page.imageCaption)]))

        // Fonts
        article.fonts.headlineFromBody = page.headlineFont.family.isEmpty
        article.fonts.subheadFromBody = page.deckFont.family.isEmpty
        let heading = page.headlineFont.family.isEmpty ? page.bodyFont : page.headlineFont
        article.fonts.headlineFamilies = families(heading.family)
        article.fonts.headlineWeight = weight(heading.weight, fallback: 700)
        article.fonts.headlineItalic = isSlanted(heading.style)
        let body = page.deckFont.family.isEmpty ? page.bodyFont : page.deckFont
        article.fonts.bodyFamilies = families(body.family)
        article.fonts.bodyWeight = weight(body.weight, fallback: 400)
        article.fonts.bodyItalic = isSlanted(body.style)
        article.fonts.byline = page.bylineFont
        article.fonts.date = page.dateFont
        article.fonts.credit = page.creditFont

        // Logo candidates, best source first.
        var logos: [LogoCandidate] = []
        let ldLogo = imageInfo(publisher?["logo"], nodes: nodes)
        if let u = URL(string: ldLogo.url, relativeTo: url)?.absoluteURL, HostSafety.looksAcceptable(u) {
            logos.append(LogoCandidate(kind: .jsonLD, url: u, width: ldLogo.width, height: ldLogo.height))
        }
        for logo in page.logos {
            guard let kind = LogoCandidate.Kind(rawValue: logo.kind) else { continue }
            if kind == .inlineSVG {
                if !logo.svg.isEmpty { logos.append(LogoCandidate(kind: kind, svg: logo.svg, width: logo.width, height: logo.height)) }
            } else if let u = URL(string: logo.url), HostSafety.looksAcceptable(u) {
                logos.append(LogoCandidate(kind: kind, url: u, width: logo.width, height: logo.height))
            }
        }
        if let url, let scheme = url.scheme, let host = url.host, let icon = URL(string: "\(scheme)://\(host)/favicon.ico"),
           !logos.contains(where: { $0.url == icon }) {
            logos.append(LogoCandidate(kind: .favicon, url: icon))
        }
        article.logoCandidates = logos
        return article
    }

    // MARK: - JSON-LD

    static let articleTypes: Set<String> = [
        "NewsArticle", "Article", "ReportageNewsArticle", "AnalysisNewsArticle", "OpinionNewsArticle", "BackgroundNewsArticle",
        "ReviewNewsArticle", "AskPublicNewsArticle", "BlogPosting", "LiveBlogPosting", "SatiricalArticle", "TechArticle",
        "ScholarlyArticle", "Report", "SocialMediaPosting",
    ]

    /// Every object in every JSON-LD block, with `@graph` and arrays flattened.
    static func jsonLDNodes(_ blocks: [String]) -> [[String: Any]] {
        var nodes: [[String: Any]] = []
        func walk(_ value: Any, depth: Int) {
            guard depth < 6 else { return }
            if let list = value as? [Any] { list.forEach { walk($0, depth: depth + 1) } }
            else if let object = value as? [String: Any] {
                nodes.append(object)
                if let graph = object["@graph"] { walk(graph, depth: depth + 1) }
                if let entity = object["mainEntity"] as? [String: Any] { walk(entity, depth: depth + 1) }
                if let entity = object["mainEntityOfPage"] as? [String: Any], entity["headline"] != nil { walk(entity, depth: depth + 1) }
            }
        }
        for block in blocks {
            let text = block.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let candidates = [text, text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\t", with: " ")]
            for candidate in candidates {
                if let value = try? JSONSerialization.jsonObject(with: Data(candidate.utf8), options: [.fragmentsAllowed]) {
                    walk(value, depth: 0)
                    break
                }
            }
        }
        return nodes
    }

    static func types(_ node: [String: Any]) -> [String] {
        if let one = node["@type"] as? String { return [one] }
        return (node["@type"] as? [Any])?.compactMap { $0 as? String } ?? []
    }

    static func articleNode(in nodes: [[String: Any]]) -> [String: Any]? {
        let stories = nodes.filter { !Set(types($0)).isDisjoint(with: articleTypes) && $0["headline"] != nil }
        return stories.first { types($0).contains { $0.hasSuffix("NewsArticle") } } ?? stories.first
            ?? nodes.first { !Set(types($0)).isDisjoint(with: articleTypes) }
    }

    /// Follows an `{"@id": …}` reference to the full object when there is one.
    static func resolve(_ object: [String: Any], nodes: [[String: Any]]) -> [String: Any] {
        guard object.count <= 2, let id = object["@id"] as? String,
              let full = nodes.first(where: { ($0["@id"] as? String) == id && $0.count > 2 }) else { return object }
        return full
    }

    static func firstObject(_ value: Any?, nodes: [[String: Any]]) -> [String: Any]? {
        if let object = value as? [String: Any] { return resolve(object, nodes: nodes) }
        if let list = value as? [Any] { return list.lazy.compactMap { firstObject($0, nodes: nodes) }.first }
        if let name = value as? String, !name.isEmpty { return ["name": name] }
        return nil
    }

    static func string(_ value: Any?) -> String {
        if let s = value as? String { return tidy(decodeEntities(s)) }
        if let list = value as? [Any] { return list.lazy.map { string($0) }.first { !$0.isEmpty } ?? "" }
        if let object = value as? [String: Any] { return string(object["@value"] ?? object["name"]) }
        return ""
    }

    static func authorNames(_ value: Any?, nodes: [[String: Any]]) -> [String] {
        var names: [String] = []
        func add(_ v: Any?) {
            if let list = v as? [Any] { list.forEach(add) }
            else if let object = v as? [String: Any] {
                let full = resolve(object, nodes: nodes)
                if let many = full["name"] as? [Any] { many.forEach(add) } else { names += splitNames(string(full["name"])) }
            } else if let s = v as? String { names += splitNames(tidy(decodeEntities(s))) }
        }
        add(value)
        return unique(names.filter(isName))
    }

    static func imageInfo(_ value: Any?, nodes: [[String: Any]]) -> (url: String, credit: String, width: Double, height: Double) {
        if let s = value as? String { return (s, "", 0, 0) }
        if let list = value as? [Any] {
            // Prefer the widest listed image.
            let all = list.map { imageInfo($0, nodes: nodes) }.filter { !$0.url.isEmpty }
            return all.max { $0.width < $1.width } ?? ("", "", 0, 0)
        }
        if let raw = value as? [String: Any] {
            let object = resolve(raw, nodes: nodes)
            let url = firstNonEmpty([string(object["url"]), string(object["contentUrl"])])
            let credit = firstNonEmpty([string(object["creditText"]), string(object["creator"]), string(object["copyrightHolder"]), string(object["author"])])
            return (url, credit, number(object["width"]), number(object["height"]))
        }
        return ("", "", 0, 0)
    }

    static func number(_ value: Any?) -> Double {
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s.trimmingCharacters(in: CharacterSet(charactersIn: "px "))) ?? 0 }
        if let object = value as? [String: Any] { return number(object["value"]) }
        return 0
    }

    // MARK: - Text clean-up

    static func tidy(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = text
        let named = ["&amp;": "&", "&quot;": "\"", "&apos;": "'", "&#39;": "'", "&lt;": "<", "&gt;": ">", "&nbsp;": " ",
                     "&rsquo;": "\u{2019}", "&lsquo;": "\u{2018}", "&rdquo;": "\u{201D}", "&ldquo;": "\u{201C}",
                     "&mdash;": "\u{2014}", "&ndash;": "\u{2013}", "&hellip;": "\u{2026}"]
        for (entity, value) in named { out = out.replacingOccurrences(of: entity, with: value) }
        let numeric = try! NSRegularExpression(pattern: #"&#(x[0-9a-fA-F]+|\d+);"#)
        let ns = out as NSString
        var result = "", cursor = 0
        for m in numeric.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            let body = ns.substring(with: m.range(at: 1))
            let code = body.hasPrefix("x") ? UInt32(body.dropFirst(), radix: 16) : UInt32(body)
            if let code, let scalar = Unicode.Scalar(code) { result.unicodeScalars.append(scalar) }
            cursor = m.range.location + m.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    static func firstNonEmpty(_ values: [String]) -> String {
        values.lazy.map(tidy).first { !$0.isEmpty } ?? ""
    }

    static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0.lowercased()).inserted }
    }

    static func fold(_ text: String) -> String {
        text.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    static func siteNameFromTitle(_ title: String) -> String {
        for separator in [" | ", " - ", " \u{2013} ", " \u{2014} "] {
            if let range = title.range(of: separator, options: .backwards) {
                let tail = tidy(String(title[range.upperBound...]))
                if tail.count >= 2 && tail.count <= 40 { return tail }
            }
        }
        return ""
    }

    /// Removes a trailing site name: "Headline - The New York Times" -> "Headline".
    static func cleanHeadline(_ raw: String, siteNames: [String]) -> String {
        var headline = tidy(decodeEntities(raw))
        // Archive pages add "(Published 2017)" to their share titles.
        headline = headline.replacingOccurrences(of: #"\s*\(Published \d{4}\)$"#, with: "", options: .regularExpression)
        let sites = Set(siteNames.map(fold).filter { !$0.isEmpty }.flatMap { name -> [String] in
            name.hasPrefix("the ") ? [name, String(name.dropFirst(4))] : [name, "the " + name]
        })
        var changed = true
        while changed {
            changed = false
            for separator in [" | ", " - ", " \u{2013} ", " \u{2014} ", " \u{00B7} ", " : ", " // "] {
                guard let range = headline.range(of: separator, options: .backwards) else { continue }
                let tail = fold(String(headline[range.upperBound...]))
                let head = tidy(String(headline[..<range.lowerBound]))
                if !tail.isEmpty, head.count >= 8, sites.contains(tail) || sites.contains(where: { tail == $0 + " com" }) {
                    headline = head
                    changed = true
                }
            }
        }
        return headline
    }

    static func repeats(_ subhead: String, _ headline: String) -> Bool {
        let a = fold(subhead), b = fold(headline)
        guard !a.isEmpty, !b.isEmpty else { return false }
        return a == b || b.contains(a) || (a.hasPrefix(b) && a.count < b.count + 12)
    }

    // MARK: - Byline

    static func splitNames(_ text: String) -> [String] {
        var t = tidy(decodeEntities(text))
        guard !t.isEmpty else { return [] }
        t = t.replacingOccurrences(of: #"^(by|written by|story by|from|analysis by|opinion by|commentary by|text by)[:\s]+"#, with: "",
                                   options: [.regularExpression, .caseInsensitive])
        // Cut anything after the names: dates, "Updated …", pipes and bullets.
        if let cut = t.range(of: #"\s*(\||\u{2022}|\u{00B7}|\bUpdated\b|\bPublished\b|\bPosted\b|\b\d{1,2}:\d{2}\b|\b(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Sept|Oct|Nov|Dec)[a-z]*\.?\s+\d{1,2}\b|\b\d{4}\b|\b\d+\s+(min|hour|day)s?\b)"#,
                              options: [.regularExpression, .caseInsensitive]) {
            t = String(t[..<cut.lowerBound])
        }
        return t.replacingOccurrences(of: #"\s+(and|&)\s+"#, with: ",", options: [.regularExpression, .caseInsensitive])
            .split(whereSeparator: { $0 == "," || $0 == ";" })
            .map { tidy(String($0)) }
            .filter { !$0.isEmpty }
    }

    static func isName(_ name: String) -> Bool {
        guard name.count >= 2, name.count <= 70 else { return false }
        let lower = name.lowercased()
        if lower.hasPrefix("http") || lower.contains("://") || lower.contains("www.") || lower.contains("@") { return false }
        if ["staff", "admin", "author", "editor", "by", "follow", "contributor", "see all", "more"].contains(lower) { return false }
        return name.rangeOfCharacter(from: .letters) != nil
    }

    /// "By A", "By A and B", "By A, B and C".
    public static func byline(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return "By \(names[0])"
        default: return "By " + names.dropLast().joined(separator: ", ") + " and " + names.last!
        }
    }

    // MARK: - Date

    static let months = ["Jan.", "Feb.", "March", "April", "May", "June", "July", "Aug.", "Sept.", "Oct.", "Nov.", "Dec."]

    /// One consistent style: "Dec. 5, 2026".
    public static func formatDate(year: Int, month: Int, day: Int) -> String? {
        guard (1...12).contains(month), (1...31).contains(day), (1800...2200).contains(year) else { return nil }
        return "\(months[month - 1]) \(day), \(year)"
    }

    /// Accepts ISO 8601 and common written dates.
    ///
    /// A timestamp with its own offset keeps the calendar date the publication wrote.
    /// A UTC timestamp is shown in `timeZone`, since UTC midnight is rarely the newsroom's day.
    public static func formatDate(_ raw: String, timeZone: TimeZone = .current) -> String? {
        let text = tidy(raw)
        guard !text.isEmpty else { return nil }

        let iso = try! NSRegularExpression(pattern: #"^(\d{4})-(\d{1,2})-(\d{1,2})(?:[T\s](\d{1,2}):(\d{2})(?::(\d{2}))?(?:\.\d+)?\s*(Z|[+-]\d{2}:?\d{2})?)?"#,
                                           options: [.caseInsensitive])
        let ns = text as NSString
        if let m = iso.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
            let part = { (i: Int) -> String in m.range(at: i).location == NSNotFound ? "" : ns.substring(with: m.range(at: i)) }
            let (y, mo, d) = (Int(part(1)) ?? 0, Int(part(2)) ?? 0, Int(part(3)) ?? 0)
            let zone = part(7).uppercased()
            if (zone == "Z" || zone == "+00:00" || zone == "+0000"), let h = Int(part(4)), let mi = Int(part(5)) {
                var utc = Calendar(identifier: .gregorian)
                utc.timeZone = TimeZone(identifier: "UTC")!
                if let date = utc.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: Int(part(6)) ?? 0)) {
                    var local = Calendar(identifier: .gregorian)
                    local.timeZone = timeZone
                    let c = local.dateComponents([.year, .month, .day], from: date)
                    return formatDate(year: c.year ?? y, month: c.month ?? mo, day: c.day ?? d)
                }
            }
            return formatDate(year: y, month: mo, day: d)
        }

        // Written dates: "December 5, 2026", "Dec. 5, 2026", "5 December 2026".
        let names = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        let monthFirst = try! NSRegularExpression(pattern: #"\b([A-Za-z]{3,9})\.?\s+(\d{1,2})(?:st|nd|rd|th)?,?\s+(\d{4})\b"#)
        if let m = monthFirst.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
           let month = names.firstIndex(of: String(ns.substring(with: m.range(at: 1)).lowercased().prefix(3))) {
            return formatDate(year: Int(ns.substring(with: m.range(at: 3))) ?? 0, month: month + 1, day: Int(ns.substring(with: m.range(at: 2))) ?? 0)
        }
        let dayFirst = try! NSRegularExpression(pattern: #"\b(\d{1,2})(?:st|nd|rd|th)?\s+([A-Za-z]{3,9})\.?,?\s+(\d{4})\b"#)
        if let m = dayFirst.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
           let month = names.firstIndex(of: String(ns.substring(with: m.range(at: 2)).lowercased().prefix(3))) {
            return formatDate(year: Int(ns.substring(with: m.range(at: 3))) ?? 0, month: month + 1, day: Int(ns.substring(with: m.range(at: 1))) ?? 0)
        }
        // Unix time in seconds or milliseconds.
        if let n = Double(text), n > 100_000_000 {
            let date = Date(timeIntervalSince1970: n > 100_000_000_000 ? n / 1000 : n)
            var local = Calendar(identifier: .gregorian)
            local.timeZone = timeZone
            let c = local.dateComponents([.year, .month, .day], from: date)
            return formatDate(year: c.year ?? 0, month: c.month ?? 0, day: c.day ?? 0)
        }
        return nil
    }

    // MARK: - Credit

    static func cleanCredit(_ raw: String) -> String {
        var t = tidy(decodeEntities(raw))
        t = t.replacingOccurrences(of: #"^(credit|photo credit|photograph|photo|image|source|photo by|photograph by|image by|illustration by)\s*[:\-\u{2013}]?\s*(by\s+)?"#,
                                   with: "", options: [.regularExpression, .caseInsensitive])
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: "()[] .\u{00A9}"))
        return t.count <= 120 ? t : ""
    }

    /// Finds "(Photo by Jane Doe/Getty Images)" or "… | Jane Doe/AP" at the end of a caption.
    static func creditFromCaption(_ caption: String) -> String {
        let t = tidy(caption)
        guard !t.isEmpty else { return "" }
        let patterns = [#"\(((?:photo|photograph|image|illustration)[^()]{3,100})\)\s*$"#,
                        #"(?:photo(?:graph)?|image|credit)s?(?: by)?:\s*([^.|]{3,80})\.?\s*$"#]
        for pattern in patterns {
            let re = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            let ns = t as NSString
            if let m = re.firstMatch(in: t, range: NSRange(location: 0, length: ns.length)) {
                return ns.substring(with: m.range(at: 1))
            }
        }
        return ""
    }

    // MARK: - Fonts

    static let genericFamilies: Set<String> = ["serif", "sans-serif", "monospace", "cursive", "fantasy", "system-ui", "ui-serif",
                                               "ui-sans-serif", "ui-monospace", "ui-rounded", "-apple-system", "blinkmacsystemfont",
                                               "inherit", "initial", "emoji", "math", "fangsong", "-webkit-standard", "-webkit-body"]

    /// Splits a CSS `font-family` value into names, keeping generic families at the end.
    static func families(_ css: String) -> [String] {
        css.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }.filter { !$0.isEmpty && $0.count < 80 }
    }

    static func isSlanted(_ style: String) -> Bool {
        let value = style.lowercased()
        return value.contains("italic") || value.contains("oblique")
    }

    static func weight(_ css: String, fallback: Int) -> Int {
        switch css.lowercased() {
        case "normal": return 400
        case "bold": return 700
        default:
            guard let n = Double(css), n.isFinite else { return fallback }
            return Int(max(1, min(1000, n.rounded())))
        }
    }
}
