import AppKit

/// Matches the publication's typeface without ever copying fonts from the publisher's site.
///
/// Order: the font saved for the publication, the same font installed on this Mac,
/// Google Fonts, publisher fallbacks, then curated substitutes. Require a real matching face.
/// Font files come only from this Mac or from Google Fonts.
public final class FontResolver: @unchecked Sendable {
    public enum Role { case headline, body }

    struct LookAlikes: Decodable {
        struct Row: Decodable { var match: String; var use: String }
        var table: [Row]
        var generic: [String: String]
    }

    private let cacheFolder: URL
    private let lookAlikes: LookAlikes
    private let installed: [String: String]          // lower-case name -> real family name
    private var memory: [String: String] = [:]       // cache key -> @font-face CSS
    private let lock = NSLock()

    static let trustedHosts: Set<String> = ["fonts.googleapis.com", "fonts.gstatic.com"]
    static let maxFontBytes = 3_000_000

    public init(cacheFolder: URL) {
        self.cacheFolder = cacheFolder
        try? FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        let table = (try? Data(contentsOf: CardResources.url("lookalike-fonts.json")))
            .flatMap { try? JSONDecoder().decode(LookAlikes.self, from: $0) }
        lookAlikes = table ?? LookAlikes(table: [], generic: ["serif": "Georgia", "sans-serif": "Helvetica Neue"])
        var map: [String: String] = [:]
        let families = NSFontManager.shared.availableFontFamilies.filter { !$0.hasPrefix(".") }.sorted()
        for family in families { map[Self.familyKey(family)] = family }
        // Exact names take precedence over normalized aliases, regardless of enumeration order.
        for family in families {
            map[family.lowercased()] = family
        }
        installed = map
    }

    public func resolve(wanted families: [String], weight: Int, italic: Bool, saved: String?, role: Role) async -> ResolvedFont {
        let real = families.filter { !MetadataExtractor.genericFamilies.contains($0.lowercased()) }
        let wanted = real.first ?? ""

        let generics = families.map { $0.lowercased() }
        let sans = generics.contains("sans-serif") || generics.contains("system-ui") || generics.contains("-apple-system")
        let serif = !sans && (generics.contains("serif") || (!wanted.isEmpty && isSerifAlias(wanted)) ||
                              (role == .headline && !generics.contains("ui-sans-serif")))
        let kind = serif ? "serif" : "sans-serif"
        let fallback = lookAlikes.generic[kind] ?? (serif ? "Georgia" : "Helvetica Neue")
        let defaults = serif ? [fallback, "Charter", "Spectral", "Baskerville", "Merriweather"]
                             : [fallback, "Avenir Next", "Inter", "Arial"]
        var candidates: [(String, FontMatch, String)] = []
        if let saved, !saved.isEmpty { candidates.append((saved, .saved, "saved for site")) }
        for (index, family) in real.prefix(5).enumerated() {
            candidates.append((family, index == 0 ? .installed : .lookAlike,
                               index == 0 ? "publication first choice" : "publication fallback"))
        }
        for family in real.prefix(3) {
            if let row = lookAlikes.table.first(where: { family.lowercased().contains($0.match) }) {
                candidates.append((row.use, .lookAlike, "substitute for " + family))
            }
        }
        let defaultMatch: FontMatch = wanted.isEmpty ? .system : .lookAlike
        candidates += defaults.map { ($0, defaultMatch, kind + " default") }

        let style = italic ? "italic" : "normal"
        var trace = ["Page families  " + (families.isEmpty ? "None detected" : families.joined(separator: ", ")),
                     "Requested face  \(weight) \(style)"]
        func selected(_ font: ResolvedFont, _ reason: String) -> ResolvedFont {
            var result = font
            result.diagnostics = trace + [reason]
            return result
        }

        var seen = Set<String>()
        var nearest: ResolvedFont?
        for (name, match, source) in candidates where seen.insert(name.lowercased()).inserted {
            if Task.isCancelled { break }
            let candidate = "\(name) (\(source))"
            if let family = installedFamily(name) {
                guard let actual = Self.closestWeight(family, to: weight, italic: italic) else {
                    trace.append("\(candidate) — no installed \(style) face")
                    continue
                }
                let font = ResolvedFont(wanted: wanted, family: family, weight: actual, italic: italic, match: match)
                if actual == weight { return selected(font, "\(candidate) — installed face matches weight and style") }
                trace.append("\(candidate) — closest installed \(style) weight is \(actual)")
                if let prior = nearest, abs(prior.weight - weight) <= abs(actual - weight) { continue }
                nearest = font
            } else {
                let lookup = await googleCSS(name, weight: weight, italic: italic)
                trace.append("\(candidate) — not installed. \(lookup.detail)")
                if let css = lookup.css {
                    let font = ResolvedFont(wanted: wanted, family: Self.titleCase(name), weight: weight, italic: italic,
                                            match: match == .installed ? .google : match, css: css)
                    return selected(font, "Google Fonts face matches weight and style")
                }
            }
        }
        if let nearest { return selected(nearest, "Used the closest available weight in the requested style") }
        return selected(ResolvedFont(wanted: wanted, family: "Georgia", weight: weight >= 600 ? 700 : 400,
                                     italic: italic, match: defaultMatch), "No matching face found. Used the default face")
    }

    private func isSerifAlias(_ family: String) -> Bool {
        ["cheltenham", "imperial", "postoni", "escrow", "financier", "garamond", "tiempos"].contains {
            family.lowercased().contains($0)
        }
    }

    /// Inspect physical faces, without asking macOS to synthesize missing traits.
    public static func closestWeight(_ family: String, to requested: Int, italic: Bool) -> Int? {
        let query = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: family] as CFDictionary)
        let keys = NSSet(object: kCTFontFamilyNameAttribute) as CFSet
        let matches = CTFontDescriptorCreateMatchingFontDescriptors(query, keys) as? [CTFontDescriptor] ?? []
        var weights = Set<Int>()
        for descriptor in matches {
            let font = CTFontCreateWithFontDescriptor(descriptor, 16, nil)
            guard CTFontGetSymbolicTraits(font).contains(.traitItalic) == italic else { continue }
            if let axes = CTFontCopyVariationAxes(font) as? [[String: Any]] {
                for axis in axes {
                    guard axis[kCTFontVariationAxisIdentifierKey as String] as? Int == 0x77676874, // wght
                          let low = axis[kCTFontVariationAxisMinimumValueKey as String] as? Double,
                          let high = axis[kCTFontVariationAxisMaximumValueKey as String] as? Double else { continue }
                    weights.insert(Int(min(high, max(low, Double(requested)))))
                }
            }
            if let data = CTFontCopyTable(font, CTFontTableTag(kCTFontTableOS2), []) as Data?, data.count >= 6 {
                weights.insert(Int(data[4]) * 256 + Int(data[5]))
            } else {
                weights.insert(CTFontGetSymbolicTraits(font).contains(.traitBold) ? 700 : 400)
            }
        }
        return weights.sorted().min { abs($0 - requested) < abs($1 - requested) }
    }

    public func named(_ family: String, weight: Int, italic: Bool, wanted: String, match: FontMatch) async -> ResolvedFont? {
        if let real = installedFamily(family) {
            guard Self.closestWeight(real, to: weight, italic: italic) == weight else { return nil }
            return ResolvedFont(wanted: wanted, family: real, weight: weight, italic: italic, match: match)
        }
        if let css = await googleCSS(family, weight: weight, italic: italic).css {
            return ResolvedFont(wanted: wanted, family: Self.titleCase(family), weight: weight, italic: italic, match: match, css: css)
        }
        return nil
    }

    func installedFamily(_ name: String) -> String? {
        if let direct = installed[name.lowercased()] ?? installed[Self.familyKey(name)] { return direct }
        // Check known CSS aliases only. A partial name is too ambiguous for an exact match.
        return Self.aliases(name).compactMap { installed[Self.familyKey($0)] }.first
    }

    static func familyKey(_ name: String) -> String {
        name.lowercased().filter { !$0.isWhitespace && $0 != "-" && $0 != "_" }
    }

    static func aliases(_ name: String) -> [String] {
        switch familyKey(name) {
        case "nytcheltenham": return ["Cheltenham", "ITC Cheltenham"]
        case "nytimperial": return ["Imperial"]
        case "nytfranklin": return ["Franklin Gothic"]
        case "nytkarnak": return ["Karnak"]
        case "postoni": return ["Postoni Standard"]
        default: return []
        }
    }

    static func titleCase(_ name: String) -> String {
        name.split(separator: " ").map { word -> String in
            // Leave words that already have capitals ("EB", "DM") alone.
            word.contains(where: \.isUppercase) ? String(word) : word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }

    // MARK: - Google Fonts

    /// `@font-face` rules with the font data embedded, or nil when Google has no such family.
    private func googleCSS(_ rawFamily: String, weight: Int, italic: Bool) async -> (css: String?, detail: String) {
        // Names with hyphens or digits-only are private aliases ("nyt-cheltenham"), never Google families.
        guard rawFamily.range(of: #"^[A-Za-z][A-Za-z0-9 ]{1,39}$"#, options: .regularExpression) != nil else {
            return (nil, "Google Fonts lookup skipped for this family name")
        }
        let family = Self.titleCase(rawFamily)
        let key = "\(family)-\(weight)-\(italic ? "i" : "n")".replacingOccurrences(of: " ", with: "_")
        let cacheFile = cacheFolder.appendingPathComponent(key + ".css")
        let remembered = recall(key)
        if let remembered { return (remembered, "Google Fonts face in memory") }
        if let saved = try? String(contentsOf: cacheFile, encoding: .utf8), Self.matches(saved, weight: weight, italic: italic) {
            remember(key, saved)
            return (saved, "Google Fonts face on disk")
        }

        let name = family.replacingOccurrences(of: " ", with: "+")
        let spec = italic ? "\(name):ital,wght@1,\(weight)" : "\(name):wght@\(weight)"
        guard let url = URL(string: "https://fonts.googleapis.com/css2?family=\(spec)&display=block") else {
            return (nil, "Invalid Google Fonts request")
        }
        let data: Data
        do {
            data = try await SafeDownloader.shared.data(from: url, maxBytes: 400_000).0
        } catch {
            return (nil, "Google Fonts request failed. " + error.localizedDescription)
        }
        guard let sheet = String(data: data, encoding: .utf8), sheet.contains("@font-face") else {
            return (nil, "Google Fonts returned no faces")
        }

        // Keep the Latin subsets and embed their files.
        let block = try! NSRegularExpression(pattern: #"/\*\s*([\w-]+)\s*\*/\s*@font-face\s*\{([^}]*)\}"#)
        let ns = sheet as NSString
        var css = ""
        var hasLatin = false
        var failure = "Google Fonts returned no usable Latin face for this weight and style"
        for m in block.matches(in: sheet, range: NSRange(location: 0, length: ns.length)) {
            let subset = ns.substring(with: m.range(at: 1))
            guard subset == "latin" || subset == "latin-ext" else { continue }
            let body = ns.substring(with: m.range(at: 2))
            guard Self.matches("@font-face {" + body + "}", weight: weight, italic: italic),
                  let src = Self.capture(#"url\((https://[^)\s]+)\)"#, in: body), let fileURL = URL(string: src),
                  let host = fileURL.host, Self.trustedHosts.contains(host), fileURL.scheme == "https" else { continue }
            let font: Data
            do {
                font = try await SafeDownloader.shared.data(from: fileURL, maxBytes: Self.maxFontBytes).0
            } catch {
                if subset == "latin" { failure = "Google Fonts download failed. " + error.localizedDescription }
                continue
            }
            guard Self.looksLikeFont(font) else {
                if subset == "latin" { failure = "Google Fonts returned an invalid font file" }
                continue
            }
            if subset == "latin" { hasLatin = true }
            let faceWeight = Self.capture(#"font-weight:\s*([0-9 ]+);"#, in: body) ?? String(weight)
            let faceStyle = Self.capture(#"font-style:\s*(\w+);"#, in: body) ?? "normal"
            let range = Self.capture(#"unicode-range:\s*([^;]+);"#, in: body).map { "unicode-range: \($0);" } ?? ""
            let format = src.hasSuffix(".woff2") ? "woff2" : (src.hasSuffix(".woff") ? "woff" : "truetype")
            css += """
                @font-face { font-family: "\(CardRenderer.cssName(family))"; font-style: \(faceStyle); font-weight: \(faceWeight.trimmingCharacters(in: .whitespaces)); \
                src: url(data:font/\(format);base64,\(font.base64EncodedString())) format("\(format)"); \(range) }

                """
        }
        guard hasLatin else { return (nil, failure) }
        try? css.write(to: cacheFile, atomically: true, encoding: .utf8)
        remember(key, css)
        return (css, "Downloaded from Google Fonts")
    }

    /// A cache key describes the request. Verify every returned subset before using it.
    static func matches(_ css: String, weight: Int, italic: Bool) -> Bool {
        let faces = css.components(separatedBy: "@font-face").dropFirst()
        return !faces.isEmpty && faces.allSatisfy { face in
            guard capture(#"font-style:\s*(\w+);"#, in: face) == (italic ? "italic" : "normal"),
                  let spec = capture(#"font-weight:\s*([0-9 ]+);"#, in: face) else { return false }
            let range = spec.split(separator: " ").compactMap { Int($0) }
            return range == [weight] || (range.count == 2 && range[0] <= weight && weight <= range[1])
        }
    }

    private func recall(_ key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return memory[key]
    }

    private func remember(_ key: String, _ css: String) {
        lock.lock()
        memory[key] = css
        lock.unlock()
    }

    static func capture(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) else { return nil }
        return (text as NSString).substring(with: m.range(at: 1))
    }

    static func looksLikeFont(_ data: Data) -> Bool {
        let b = [UInt8](data.prefix(4))
        guard b.count == 4 else { return false }
        return b == [0x77, 0x4F, 0x46, 0x32] || b == [0x77, 0x4F, 0x46, 0x46]       // wOF2, wOFF
            || b == [0x00, 0x01, 0x00, 0x00] || b == [0x4F, 0x54, 0x54, 0x4F]       // TrueType, OpenType
    }
}
