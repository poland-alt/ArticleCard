import Foundation

public enum LibraryError: LocalizedError {
    case badDomain(String)
    case notFound(String)
    case badImage
    case badImport(String)

    public var errorDescription: String? {
        switch self {
        case .badDomain(let d): return "\u{201C}\(d)\u{201D} is not a valid domain."
        case .notFound(let d): return "No saved publication for \(d)."
        case .badImage: return "That file is not a usable image."
        case .badImport(let why): return "The library file was rejected: \(why)"
        }
    }
}

/// A logo that is ready to use: a flat PNG plus what is known about it.
public struct ResolvedLogo: Equatable, Sendable {
    public var png: Data
    public var tone: LogoTone
    public var sourceURL: String
    public var sourceLabel: String
    public var isVector: Bool

    public init(png: Data, tone: LogoTone, sourceURL: String, sourceLabel: String, isVector: Bool) {
        self.png = png
        self.tone = tone
        self.sourceURL = sourceURL
        self.sourceLabel = sourceLabel
        self.isVector = isVector
    }
}

/// Saved publications: `logos/index.json` plus one or two PNG files per publication.
///
/// Lives in the app's Application Support folder, outside the app bundle and the repository,
/// so updates never touch it.
public final class LogoLibrary: @unchecked Sendable {
    public static let bundleID = "app.articlecard.ArticleCard"
    static let maxLogoBytes = 3_000_000

    public let root: URL
    public var logosFolder: URL { root.appendingPathComponent("logos", isDirectory: true) }
    public var fontsFolder: URL { root.appendingPathComponent("fonts", isDirectory: true) }
    var indexURL: URL { logosFolder.appendingPathComponent("index.json") }

    private var entries: [String: Publication] = [:]
    private let lock = NSLock()

    public init(root: URL = LogoLibrary.defaultRoot()) {
        self.root = root
        try? FileManager.default.createDirectory(at: logosFolder, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: fontsFolder, withIntermediateDirectories: true)
        load()
    }

    /// The app is sandboxed, so its Application Support folder is inside its container.
    /// The command-line tool is not, and uses the app's folder when the app has been run.
    public static func defaultRoot() -> URL {
        let fm = FileManager.default
        // For tests and trial runs: keep the library somewhere else.
        if let override = ProcessInfo.processInfo.environment["ARTICLECARD_LIBRARY"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let own = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ArticleCard", isDirectory: true)
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil { return own }
        let container = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/\(bundleID)/Data/Library/Application Support/ArticleCard", isDirectory: true)
        return fm.fileExists(atPath: container.path) ? container : own
    }

    // MARK: - Reading

    public var publications: [Publication] {
        lock.lock(); defer { lock.unlock() }
        return entries.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public func publication(for domain: String) -> Publication? {
        lock.lock(); defer { lock.unlock() }
        return entries[Domain.normalise(domain)]
    }

    public func logoData(_ publication: Publication, dark: Bool) -> Data? {
        guard let name = dark ? publication.fileDark : publication.file, isSafeFileName(name) else { return nil }
        return try? Data(contentsOf: logosFolder.appendingPathComponent(name))
    }

    /// Any logo the publication has, for showing in a list.
    public func thumbnailData(_ publication: Publication) -> Data? {
        logoData(publication, dark: false) ?? logoData(publication, dark: true)
    }

    // MARK: - Writing

    /// Saves a logo into the slot that suits it: light artwork goes to `file_dark`, anything else to `file`.
    @discardableResult
    public func save(domain rawDomain: String, name: String, logo: ResolvedLogo?, slot: Bool? = nil,
                     headlineFont: ResolvedFont? = nil, bodyFont: ResolvedFont? = nil) throws -> Publication {
        let domain = Domain.normalise(rawDomain)
        guard Domain.isValid(domain) else { throw LibraryError.badDomain(rawDomain) }
        lock.lock(); defer { lock.unlock() }
        var entry = entries[domain] ?? Publication(domain: domain, name: name.isEmpty ? domain : name)
        if !name.isEmpty { entry.name = name }
        if let logo {
            guard ImageTools.sniffType(logo.png) == "image/png", logo.png.count <= Self.maxLogoBytes else { throw LibraryError.badImage }
            let dark = slot ?? (logo.tone == .light)
            let file = dark ? "\(domain)-dark.png" : "\(domain).png"
            try logo.png.write(to: logosFolder.appendingPathComponent(file), options: .atomic)
            if dark { entry.fileDark = file } else { entry.file = file }
            if !logo.sourceURL.isEmpty { entry.sourceURL = logo.sourceURL }
        }
        if let headlineFont {
            entry.headlineFont = headlineFont.family
            entry.headlineWeight = headlineFont.weight
            entry.headlineItalic = headlineFont.italic
        }
        if let bodyFont {
            entry.bodyFont = bodyFont.family
            entry.bodyWeight = bodyFont.weight
        }
        entry.savedAt = Date()
        entries[domain] = entry
        try persist()
        return entry
    }

    /// Adds or replaces a logo from any image file (PNG, JPEG, WebP, GIF or SVG).
    @discardableResult
    public func saveLogo(domain: String, name: String = "", imageData: Data, sourceURL: String = "", dark: Bool? = nil) async throws -> Publication {
        guard let logo = await LogoResolver.prepare(imageData, sourceURL: sourceURL, label: "added by hand") else { throw LibraryError.badImage }
        return try save(domain: domain, name: name, logo: logo, slot: dark)
    }

    public func setFont(domain rawDomain: String, headline: String?, body: String? = nil) throws {
        let domain = Domain.normalise(rawDomain)
        lock.lock(); defer { lock.unlock() }
        guard var entry = entries[domain] else { throw LibraryError.notFound(domain) }
        if let headline { entry.headlineFont = CardRenderer.cssName(headline) }
        if let body { entry.bodyFont = CardRenderer.cssName(body) }
        entries[domain] = entry
        try persist()
    }

    public func rename(domain rawDomain: String, to name: String) throws {
        let domain = Domain.normalise(rawDomain)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock(); defer { lock.unlock() }
        guard var entry = entries[domain] else { throw LibraryError.notFound(domain) }
        guard !trimmed.isEmpty else { return }
        entry.name = String(trimmed.prefix(120))
        entries[domain] = entry
        try persist()
    }

    public func remove(domain rawDomain: String) throws {
        let domain = Domain.normalise(rawDomain)
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries.removeValue(forKey: domain) else { throw LibraryError.notFound(domain) }
        for name in [entry.file, entry.fileDark].compactMap({ $0 }) where isSafeFileName(name) {
            try? FileManager.default.removeItem(at: logosFolder.appendingPathComponent(name))
        }
        try persist()
    }

    /// Puts back an entry exactly as it was, for Undo.
    public func restore(_ entry: Publication, logo: Data?, logoDark: Data?) throws {
        guard Domain.isValid(entry.domain) else { throw LibraryError.badDomain(entry.domain) }
        lock.lock(); defer { lock.unlock() }
        var copy = entry
        copy.file = nil
        copy.fileDark = nil
        if let logo {
            copy.file = "\(entry.domain).png"
            try logo.write(to: logosFolder.appendingPathComponent(copy.file!), options: .atomic)
        }
        if let logoDark {
            copy.fileDark = "\(entry.domain)-dark.png"
            try logoDark.write(to: logosFolder.appendingPathComponent(copy.fileDark!), options: .atomic)
        }
        entries[entry.domain] = copy
        try persist()
    }

    // MARK: - Sharing the library as one file

    struct Shared: Codable {
        struct Item: Codable {
            var domain: String
            var name: String
            var source_url: String?
            var saved_at: Date?
            var headline_font: String?
            var body_font: String?
            var headline_weight: Int?
            var body_weight: Int?
            var headline_italic: Bool?
            var logo_png: Data?
            var logo_dark_png: Data?
        }
        var format: String
        var version: Int
        var publications: [Item]
    }

    static let sharedFormat = "articlecard-library"
    static let maxImportBytes = 60_000_000
    static let maxImportEntries = 2000

    public func exportData() throws -> Data {
        let items = publications.map { p in
            Shared.Item(domain: p.domain, name: p.name, source_url: p.sourceURL, saved_at: p.savedAt,
                        headline_font: p.headlineFont, body_font: p.bodyFont, headline_weight: p.headlineWeight,
                        body_weight: p.bodyWeight, headline_italic: p.headlineItalic,
                        logo_png: logoData(p, dark: false), logo_dark_png: logoData(p, dark: true))
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Shared(format: Self.sharedFormat, version: 1, publications: items))
    }

    /// Checks a shared library file against the fixed format and merges it in.
    /// File names are rebuilt from the domain, so nothing in the file can choose a path.
    @discardableResult
    public func importData(_ data: Data) throws -> Int {
        guard data.count <= Self.maxImportBytes else { throw LibraryError.badImport("the file is too large") }
        // Reject unexpected fields before decoding.
        guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw LibraryError.badImport("not a library file") }
        guard Set(top.keys) == ["format", "version", "publications"], top["format"] as? String == Self.sharedFormat,
              top["version"] as? Int == 1, let rawItems = top["publications"] as? [[String: Any]] else {
            throw LibraryError.badImport("not a library file, or made by a newer version")
        }
        guard rawItems.count <= Self.maxImportEntries else { throw LibraryError.badImport("too many entries") }
        let allowed: Set<String> = ["domain", "name", "source_url", "saved_at", "headline_font", "body_font", "headline_weight",
                                    "body_weight", "headline_italic", "logo_png", "logo_dark_png"]
        for item in rawItems where !Set(item.keys).isSubset(of: allowed) {
            throw LibraryError.badImport("an entry has unexpected fields")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let shared = try? decoder.decode(Shared.self, from: data) else { throw LibraryError.badImport("an entry is malformed") }

        // Validate everything first, then write.
        var checked: [(Shared.Item, Data?, Data?)] = []
        for item in shared.publications {
            guard item.domain == Domain.normalise(item.domain), Domain.isValid(item.domain) else {
                throw LibraryError.badImport("\u{201C}\(item.domain.prefix(60))\u{201D} is not a valid domain")
            }
            guard !item.name.isEmpty, item.name.count <= 120 else { throw LibraryError.badImport("an entry has a bad name") }
            if let s = item.source_url, s.count > 2000 || !(s.isEmpty || URL(string: s).map(HostSafety.looksAcceptable) == true) {
                throw LibraryError.badImport("an entry has a bad source link")
            }
            for weight in [item.headline_weight, item.body_weight].compactMap({ $0 }) where !(1...1000).contains(weight) {
                throw LibraryError.badImport("an entry has a bad font weight")
            }
            var logos: [Data?] = []
            for raw in [item.logo_png, item.logo_dark_png] {
                guard let raw else { logos.append(nil); continue }
                // Re-encode rather than trust the bytes.
                guard raw.count <= Self.maxLogoBytes, ImageTools.sniffType(raw) == "image/png",
                      let image = ImageTools.cgImage(from: raw), image.width <= 4000, image.height <= 4000,
                      let clean = ImageTools.pngData(image) else {
                    throw LibraryError.badImport("the logo for \(item.domain) is not a valid PNG or is too large")
                }
                logos.append(clean)
            }
            checked.append((item, logos[0], logos[1]))
        }
        for (item, logo, logoDark) in checked {
            var entry = Publication(domain: item.domain, name: item.name, sourceURL: item.source_url, savedAt: item.saved_at ?? Date())
            entry.headlineFont = item.headline_font.map(CardRenderer.cssName)
            entry.bodyFont = item.body_font.map(CardRenderer.cssName)
            entry.headlineWeight = item.headline_weight
            entry.bodyWeight = item.body_weight
            entry.headlineItalic = item.headline_italic
            try restore(entry, logo: logo, logoDark: logoDark)
        }
        return checked.count
    }

    // MARK: - Index file

    private func isSafeFileName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.contains("..") && !name.hasPrefix(".") && name.hasSuffix(".png")
    }

    private func load() {
        guard let data = try? Data(contentsOf: indexURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let map = try? decoder.decode([String: Publication].self, from: data) else { return }
        entries = map.filter { Domain.isValid($0.key) && $0.key == $0.value.domain }
    }

    private func persist() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: logosFolder, withIntermediateDirectories: true)
        try encoder.encode(entries).write(to: indexURL, options: .atomic)
    }
}
