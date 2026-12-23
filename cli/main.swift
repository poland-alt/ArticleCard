import AppKit
import ArticleCardCore

// article-card: the optional command-line way into the same pipeline the Mac app uses.

let usage = """
    article-card <url> [options]            make a card from an article link
    article-card --manual [url] [options]   skip fetching and type the fields in

    Options
      --theme light|dark     card theme (default light; dark adds -dark to the file name)
      --subhead | --no-subhead
      --image | --no-image   include the article's lead image
      --credit | --no-credit show the photo credit under the image
      --align <list>         align parts left, center or right, e.g. "logo=center;headline=center"
                             (logo, headline, subhead, image, credit, meta)
      --center-logo          the same as --align logo=center
      --shape 16:9|4:5|3:4|1:1        card shape (default 16:9)
      --photo-shape full|4:5|3:4|1:1  photo shape, with --image (default full: the whole photo, uncropped)
      --headline-size <n>    headline size (the card is 1600 wide; default is the largest that fits)
      --subhead-size <n> | --byline-size <n> | --credit-size <n>
      --headline-font <name> | --subhead-font <name> | --byline-font <name> | --credit-font <name>
                             a font installed on this Mac, for this card only
      --move <list>          shift parts of the card, e.g. "logo=0,-20;headline=40,10"
                             (logo, headline, subhead, image, credit, meta; pixels right,down)
      --out <folder>         where to save (default ~/Pictures/Article Cards)
      --psd                  also save a layered Photoshop file
      --save-logo            save a freshly pulled logo and fonts without asking
      --ai                   let the optional AI fallback fill fields left empty
      --yes                  do not ask anything; use the flags and defaults
      --fields               print what was extracted and stop, without making a card
      --headline, --subhead-text, --byline, --date, --credit-text, --publication <text>
                             set a field directly (handy with --manual and --yes)

    Library
      article-card logo list
      article-card logo save <domain> <file-or-url> [--dark] [--name <publication name>]
      article-card logo remove <domain>
      article-card logo repull <domain>
      article-card font set <domain> <font name> [--body]
    """

struct Flags {
    var positional: [String] = []
    var values: [String: String] = [:]
    var switches: Set<String> = []

    static let valued: Set<String> = ["theme", "out", "headline", "subhead-text", "byline", "date", "credit-text", "publication", "name", "headline-size", "subhead-size", "byline-size", "credit-size", "headline-font", "subhead-font", "byline-font", "credit-font", "move", "align", "shape", "photo-shape"]

    init(_ args: [String]) {
        var i = 0
        while i < args.count {
            let a = args[i]
            if a.hasPrefix("--") {
                let key = String(a.dropFirst(2))
                if Flags.valued.contains(key), i + 1 < args.count { values[key] = args[i + 1]; i += 1 } else { switches.insert(key) }
            } else {
                positional.append(a)
            }
            i += 1
        }
    }

    func has(_ name: String) -> Bool { switches.contains(name) }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("article-card: " + message + "\n").utf8))
    exit(1)
}

let interactive = isatty(STDIN_FILENO) == 1

func ask(_ question: String, default answer: Bool) -> Bool {
    print("\(question) [\(answer ? "Y/n" : "y/N")] ", terminator: "")
    guard let line = readLine()?.trimmingCharacters(in: .whitespaces).lowercased(), !line.isEmpty else { return answer }
    return line.hasPrefix("y")
}

func prompt(_ label: String, current: String) -> String {
    print(current.isEmpty ? "\(label): " : "\(label) [\(current)]: ", terminator: "")
    guard let line = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty else { return current }
    return line == "-" ? "" : line
}

func show(_ card: PreparedCard) {
    let a = card.article
    func row(_ label: String, _ value: String, ai: Bool = false) {
        print("  " + label.padding(toLength: 15, withPad: " ", startingAt: 0) + (value.isEmpty ? "(none)" : value) + (ai ? "   [filled by AI: check it]" : ""))
    }
    let logo: String
    if let fresh = card.freshLogo { logo = "pulled from the \(fresh.sourceLabel), not saved yet" }
    else if card.publication != nil, card.logoForLight != nil || card.logoForDark != nil { logo = "saved library logo for \(a.domain)" }
    else { logo = "" }
    print("")
    row("Site", a.publicationName.isEmpty ? a.domain : "\(a.publicationName) (\(a.domain))")
    row("Logo", logo)
    row("Headline", a.headline, ai: a.aiFilled.contains("headline"))
    row("Subhead", a.subhead, ai: a.aiFilled.contains("subhead"))
    row("Byline", a.byline, ai: a.aiFilled.contains("byline"))
    row("Date", a.date, ai: a.aiFilled.contains("date"))
    row("Image", card.image != nil ? (a.imageURL?.absoluteString ?? "yes") : card.imageNote)
    if card.image != nil { row("Credit", a.credit) }
    row("Headline font", card.headlineFont.summary)
    row("Text font", card.bodyFont.summary)
    print("")
}

@main
struct CLI {
    @MainActor
    static func main() async {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)

        let args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty || args.contains("--help") || args.contains("-h") { print(usage); exit(args.isEmpty ? 1 : 0) }
        let flags = Flags(args)
        let pipeline = CardPipeline()

        do {
            switch flags.positional.first {
            case "logo": try await logo(flags, pipeline)
            case "font": try font(flags, pipeline)
            case "fixture": try await fixture(flags)
            default: try await card(flags, pipeline)
            }
        } catch {
            fail(error.localizedDescription)
        }
        exit(0)
    }

    // MARK: - Card

    @MainActor
    static func card(_ flags: Flags, _ pipeline: CardPipeline) async throws {
        let link = flags.positional.first.flatMap(CardPipeline.parseLink)
        if flags.positional.first != nil && link == nil { fail("that is not a link the tool accepts. Only public http and https links work.") }
        if flags.has("ai") { pipeline.aiFallback = .standard() }

        var prepared: PreparedCard
        var manual = flags.has("manual")
        if manual {
            prepared = await pipeline.prepareManual(link: link)
        } else {
            guard let link else { fail("give an article link, or use --manual.") }
            do {
                print("Loading \(link.absoluteString) …")
                prepared = try await pipeline.prepare(link)
            } catch let error as FetchError where error.suggestsManual {
                print("\(error.localizedDescription)")
                guard interactive, !flags.has("yes"), ask("Type the fields in by hand instead?", default: true) else {
                    fail("no card made. Run again with --manual to type the fields in.")
                }
                manual = true
                prepared = await pipeline.prepareManual(link: link)
            }
        }

        // Field overrides from flags
        for (flag, field) in [("headline", "headline"), ("subhead-text", "subhead"), ("byline", "byline"), ("date", "date")] {
            if let value = flags.values[flag] { prepared.article.set(field, to: value) }
        }
        if let v = flags.values["credit-text"] { prepared.article.credit = v }
        if let v = flags.values["publication"] { prepared.article.publicationName = v }

        let quiet = flags.has("yes") || !interactive
        if manual && !quiet {
            print("Type each field and press Return. Leave blank to keep what is shown; type - to clear.")
            prepared.article.publicationName = prompt("Publication", current: prepared.article.publicationName)
            for field in Article.fieldNames {
                prepared.article.set(field, to: prompt(field.capitalized, current: prepared.article.value(of: field)))
            }
        }

        var options = CardOptions()
        if let theme = flags.values["theme"] {
            guard let t = CardTheme(rawValue: theme.lowercased()) else { fail("--theme must be light or dark.") }
            options.theme = t
        }
        if flags.has("center-logo") { options.alignments[.logo] = .center }
        for part in (flags.values["align"] ?? "").split(separator: ";") {
            let pair = part.split(separator: "=").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard pair.count == 2, let element = CardElement(rawValue: pair[0]), let alignment = CardAlignment(rawValue: pair[1]) else {
                fail("--align takes entries like logo=center separated by semicolons (left, center or right).")
            }
            options.alignments[element] = alignment
        }
        if let text = flags.values["shape"] {
            guard let shape = CardShape.allCases.first(where: { $0.label == text.lowercased().replacingOccurrences(of: "x", with: ":") }) else {
                fail("--shape must be 16:9, 4:5, 3:4 or 1:1.")
            }
            options.cardShape = shape
        }
        if let text = flags.values["photo-shape"] {
            guard let shape = PhotoShape.allCases.first(where: { $0.label.lowercased() == text.lowercased().replacingOccurrences(of: "x", with: ":") }) else {
                fail("--photo-shape must be full, 4:5, 3:4 or 1:1.")
            }
            options.photoShape = shape
        }
        for (flag, element) in [("headline-size", CardElement.headline), ("subhead-size", .subhead), ("byline-size", .meta), ("credit-size", .credit)] {
            guard let text = flags.values[flag] else { continue }
            let range = element.sizeRange
            guard let size = Double(text), range.contains(size) else {
                fail("--\(flag) must be a number from \(Int(range.lowerBound)) to \(Int(range.upperBound)).")
            }
            options.sizes[element] = size
        }
        for (flag, element) in [("headline-font", CardElement.headline), ("subhead-font", .subhead), ("byline-font", .meta), ("credit-font", .credit)] {
            guard let name = flags.values[flag] else { continue }
            guard NSFontManager.shared.availableFontFamilies.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                fail("--\(flag): no font called \"\(name)\" is installed on this Mac.")
            }
            options.fonts[element] = name
        }
        for part in (flags.values["move"] ?? "").split(separator: ";") {
            let pair = part.split(separator: "=").map { $0.trimmingCharacters(in: .whitespaces) }
            let numbers = pair.count == 2 ? pair[1].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) } : []
            guard pair.count == 2, let element = CardElement(rawValue: pair[0]), numbers.count == 2 else {
                fail("--move takes entries like logo=0,-20 separated by semicolons.")
            }
            options.offsets[element] = CardOffset(x: numbers[0], y: numbers[1])
        }

        show(prepared)
        if flags.has("fields") { return }               // just report what was found

        // Confirm or correct before rendering.
        if !quiet {
            while !ask("Make the card with these?", default: true) {
                print("Leave blank to keep a field; type - to clear it.")
                for field in Article.fieldNames {
                    prepared.article.set(field, to: prompt(field.capitalized, current: prepared.article.value(of: field)))
                }
                if prepared.image != nil { prepared.article.credit = prompt("Credit", current: prepared.article.credit) }
                show(prepared)
            }
        }
        guard !prepared.article.headline.isEmpty else { fail("there is no headline. Use --manual or --headline.") }

        // Subhead, image and credit: the flags decide; with neither flag, ask.
        func choice(_ on: String, _ off: String, available: Bool, question: String, fallback: Bool) -> Bool {
            guard available else { return false }
            if flags.has(on) { return true }
            if flags.has(off) { return false }
            return quiet ? fallback : ask(question, default: fallback)
        }
        options.showSubhead = choice("subhead", "no-subhead", available: !prepared.article.subhead.isEmpty,
                                     question: "Include the subhead?", fallback: true)
        if (flags.has("image")) && prepared.image == nil { print("Note: \(prepared.imageNote) Making the text-only card.") }
        options.showImage = choice("image", "no-image", available: prepared.image != nil,
                                   question: "Include the article image?", fallback: false)
        if options.showImage {
            if prepared.article.credit.isEmpty && !quiet && !flags.has("no-credit") {
                print("No photo credit was found.")
                prepared.article.credit = prompt("Type a credit, or leave blank for none", current: "")
            }
            options.showCredit = choice("credit", "no-credit", available: !prepared.article.credit.isEmpty,
                                        question: "Show the photo credit?", fallback: true)
        }

        // Save the logo and fonts for next time.
        if prepared.hasUnsavedLibraryData, Domain.isValid(prepared.article.domain) {
            let what = prepared.freshLogo != nil ? "this logo and these fonts" : "these fonts"
            if flags.has("save-logo") || (!quiet && ask("Save \(what) for \(prepared.article.domain)?", default: true)) {
                try pipeline.saveToLibrary(&prepared)
                print("Saved to the library for \(prepared.article.domain).")
            }
        }

        let (output, warnings) = try await pipeline.render(prepared, options: options)
        warnings.forEach { print("Note: \($0)") }
        if output.droppedSubhead { print("Note: the subhead was left out because there was not enough room.") }
        if output.headlineTruncated { print("Note: the headline was too long and has been cut short.") }

        let folder = URL(fileURLWithPath: NSString(string: flags.values["out"] ?? "~/Pictures/Article Cards").expandingTildeInPath, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = CardPipeline.fileName(for: prepared.article, options: options)
        let png = folder.appendingPathComponent(base + ".png")
        try PNGExporter.write(output, to: png)
        print(png.path)
        if flags.has("psd") {
            let psd = folder.appendingPathComponent(base + ".psd")
            try await pipeline.psd(prepared, options: options).write(to: psd, options: .atomic)
            print(psd.path)
        }
    }

    // MARK: - Logo library

    @MainActor
    static func logo(_ flags: Flags, _ pipeline: CardPipeline) async throws {
        let p = flags.positional
        let library = pipeline.library
        switch p.dropFirst().first {
        case "list":
            let all = library.publications
            if all.isEmpty { print("No saved publications yet."); return }
            for pub in all {
                let logos = [pub.file != nil ? "logo" : nil, pub.fileDark != nil ? "dark-card logo" : nil].compactMap { $0 }.joined(separator: " + ")
                let fonts = [pub.headlineFont, pub.bodyFont].compactMap { $0 }.joined(separator: " / ")
                print("\(pub.domain.padding(toLength: 28, withPad: " ", startingAt: 0)) \(pub.name)   [\(logos.isEmpty ? "no logo" : logos)]\(fonts.isEmpty ? "" : "   fonts: \(fonts)")")
            }
            print("\nLibrary folder: \(library.root.path)")
        case "save":
            guard p.count >= 4 else { fail("usage: article-card logo save <domain> <file-or-url>") }
            let data: Data, source: String
            if let url = CardPipeline.parseLink(p[3]), p[3].contains("://") {
                (data, _) = try await SafeDownloader.shared.data(from: url, maxBytes: 3_000_000)
                source = url.absoluteString
            } else {
                data = try Data(contentsOf: URL(fileURLWithPath: NSString(string: p[3]).expandingTildeInPath))
                source = ""
            }
            let entry = try await library.saveLogo(domain: p[2], name: flags.values["name"] ?? "", imageData: data, sourceURL: source,
                                             dark: flags.has("dark") ? true : nil)
            print("Saved the logo for \(entry.domain) (\(entry.name)).")
        case "remove":
            guard p.count >= 3 else { fail("usage: article-card logo remove <domain>") }
            if interactive && !flags.has("yes") && !ask("Remove \(Domain.normalise(p[2])) from the library?", default: false) { return }
            try library.remove(domain: p[2])
            print("Removed \(Domain.normalise(p[2])).")
        case "repull":
            guard p.count >= 3 else { fail("usage: article-card logo repull <domain>") }
            let domain = Domain.normalise(p[2])
            guard Domain.isValid(domain), let home = URL(string: "https://\(domain)/") else { fail("that is not a valid domain.") }
            print("Loading \(home.absoluteString) …")
            let article = try await pipeline.fetch(home)
            let found = await LogoResolver.all(article.logoCandidates, referer: home)
            guard !found.isEmpty else { fail("no logo candidates were found on \(domain).") }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("article-card-repull-\(domain)", isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (i, logo) in found.enumerated() {
                let file = folder.appendingPathComponent("\(i + 1).png")
                try logo.png.write(to: file)
                let size = ImageTools.cgImage(from: logo.png).map { "\($0.width)x\($0.height)" } ?? ""
                print("  \(i + 1). \(logo.sourceLabel), \(size), \(logo.tone.rawValue) artwork  ->  \(file.path)")
            }
            guard interactive else { print("Run again in a terminal to choose one, or use: article-card logo save \(domain) <file>"); return }
            print("Which one should be saved? (number, or Return to cancel) ", terminator: "")
            guard let pick = readLine().flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), found.indices.contains(pick - 1) else { return }
            let name = library.publication(for: domain)?.name ?? article.publicationName
            try library.save(domain: domain, name: name, logo: found[pick - 1])
            print("Saved logo \(pick) for \(domain).")
        default:
            fail("logo commands: list, save, remove, repull.")
        }
    }

    @MainActor
    static func font(_ flags: Flags, _ pipeline: CardPipeline) throws {
        let p = flags.positional
        guard p.count >= 4, p[1] == "set" else { fail("usage: article-card font set <domain> <font name> [--body]") }
        let name = p[3...].joined(separator: " ")
        if pipeline.library.publication(for: p[2]) == nil {
            try pipeline.library.save(domain: p[2], name: "", logo: nil)
        }
        try pipeline.library.setFont(domain: p[2], headline: flags.has("body") ? nil : name, body: flags.has("body") ? name : nil)
        print("\(flags.has("body") ? "Text" : "Headline") font for \(Domain.normalise(p[2])) is now \(name).")
    }

    /// Developer helper: saves a trimmed copy of a page for the test fixtures.
    @MainActor
    static func fixture(_ flags: Flags) async throws {
        let p = flags.positional
        guard p.count >= 3, let url = CardPipeline.parseLink(p[1]) else { fail("usage: article-card fixture <url> <output.html>") }
        let fetcher = PageFetcher()
        let html = try await fetcher.fixtureHTML(url)
        withExtendedLifetime(fetcher) {}
        try html.write(toFile: p[2], atomically: true, encoding: .utf8)
        print("\(p[2])  (\(html.utf8.count / 1024) KB)")
    }
}
