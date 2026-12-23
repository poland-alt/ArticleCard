import AppKit
import WebKit

public enum RenderError: LocalizedError {
    case templateMissing(String)
    case snapshotFailed
    case loadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .templateMissing(let name): return "The card template file \(name) is missing."
        case .snapshotFailed: return "The card could not be drawn."
        case .loadFailed(let why): return "The card template failed to load: \(why)"
        }
    }
}

/// Fills the HTML template and photographs it in a locked-down web view:
/// page JavaScript off, no network, nothing persisted.
@MainActor
public final class CardRenderer: NSObject, WKNavigationDelegate {
    /// Export scale: the template is laid out in CSS pixels and photographed at twice that.
    public static let exportScale = 2
    /// Size of the card being drawn, in exported pixels. Read from the template's canvas.
    private var pixelSize = (width: 3200, height: 1800)

    /// PSD layers, bottom to top. `id` matches `layer-<id>` in the template.
    public static let layers: [(id: String, name: String)] = [
        ("background", "Card background"),
        ("logo", "Logo"),
        ("headline", "Headline"),
        ("subhead", "Subhead"),
        ("image", "Article image"),
        ("credit", "Photo credit"),
        ("meta", "Byline and date"),
    ]

    public struct Output {
        public let frame: Frame
        public let png: Data
        public var image: CGImage { frame.image }
        public var droppedSubhead: Bool { frame.droppedSubhead }
        public var headlineSize: Int { frame.headlineSize }
        public var headlineTruncated: Bool { frame.headlineTruncated }
        public var rects: [CardElement: CGRect] { frame.rects }
        public var cardRect: CGRect { frame.cardRect }
        public var sizes: [CardElement: Double] { frame.sizes }
        public var canvas: CGSize { frame.canvas }
    }

    public struct Frame {
        public let image: CGImage
        /// The subhead was asked for but left out because space ran out.
        public let droppedSubhead: Bool
        public let headlineSize: Int
        public let headlineTruncated: Bool
        /// Where each element ended up, in template pixels from the top left of the canvas.
        public let rects: [CardElement: CGRect]
        /// The card itself, inside the canvas.
        public let cardRect: CGRect
        /// Rendered text sizes in template pixels and logo scale in percent.
        public let sizes: [CardElement: Double]
        /// Canvas in template pixels, independent of snapshot resolution.
        public let canvas: CGSize
    }

    public typealias Layer = PSDExporter.Layer

    private var webView: WKWebView?
    private var window: NSWindow?
    private var loading: CheckedContinuation<Void, Error>?
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private static var blockNetwork: WKContentRuleList?

    public override init() { super.init() }

    // MARK: - Public

    public func render(_ content: CardContent, options: CardOptions) async throws -> Output {
        let frame = try await draw(content, options: options, preview: false)
        try Task.checkCancellation()
        let image = frame.image
        let encoded = await Task.detached(priority: Task.currentPriority) { ImageTools.pngData(image) }.value
        guard let png = encoded else { throw RenderError.snapshotFailed }
        return Output(frame: frame, png: png)
    }

    public func preview(_ content: CardContent, options: CardOptions) async throws -> Frame {
        try await draw(content, options: options, preview: true)
    }

    private func draw(_ content: CardContent, options: CardOptions, preview: Bool) async throws -> Frame {
        await lock()
        defer { unlock() }
        try Task.checkCancellation()
        let fit = try await load(content, options)
        try Task.checkCancellation()
        let image = try await snapshot(preview: preview, paper: options.treatment != .none)
        var rects: [CardElement: CGRect] = [:], sizes: [CardElement: Double] = [:]
        for element in CardElement.allCases {
            if let r = fit.rects?[element.rawValue], r.count == 4 { rects[element] = CGRect(x: r[0], y: r[1], width: r[2], height: r[3]) }
            if let s = fit.sizes?[element.rawValue] { sizes[element] = s }
        }
        return Frame(image: image, droppedSubhead: fit.droppedSubhead,
                      headlineSize: fit.size, headlineTruncated: fit.truncated, rects: rects,
                      cardRect: (fit.rects?["card"]).flatMap { $0.count == 4 ? CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) : nil } ?? .zero,
                      sizes: sizes,
                      canvas: CGSize(width: pixelSize.width / Self.exportScale, height: pixelSize.height / Self.exportScale))
    }

    /// The flat card plus one image per element, for the PSD export.
    public func renderLayers(_ content: CardContent, options: CardOptions) async throws -> (composite: CGImage, layers: [Layer]) {
        await lock()
        defer { unlock() }
        _ = try await load(content, options)
        // Layer isolation mutates the document. Discard it if a snapshot fails.
        defer { document = nil }
        let composite = try await snapshot(paper: options.treatment != .none)
        var layers: [Layer] = []
        for layer in Self.layers {
            let present = try await js("""
                (function(){var e=document.querySelector('.layer-\(layer.id)');
                return !!e && getComputedStyle(e).display!=='none';})()
                """) as? Bool ?? false
            guard present else { continue }
            _ = try await js("document.body.dataset.only='\(layer.id)'; true")
            let image = try await snapshot(paper: options.treatment != .none && layer.id == "background")
            let blend: PSDExporter.BlendMode = layer.id == "image" && (options.treatment == .photocopy || options.treatment == .torn)
                ? (options.theme == .light ? .multiply : .screen) : .normal
            layers.append(Layer(name: layer.name, image: image, blendMode: blend))
        }
        _ = try await js("delete document.body.dataset.only; true")
        return (composite, layers)
    }

    /// The filled template. Every value from the article is escaped.
    public nonisolated static func html(_ content: CardContent, options: CardOptions) throws -> String {
        guard let template = try? CardResources.text("card.html") else { throw RenderError.templateMissing("card.html") }
        guard let css = try? CardResources.text("card.css") else { throw RenderError.templateMissing("card.css") }

        let showImage = options.showImage && content.image != nil
        var values: [String: String] = [
            "theme": options.theme.rawValue,
            "shadow": options.logoShadow ? "on" : "",
            "layout": showImage ? "has-image" : "text-only",
            "shape": options.cardShape.rawValue,
            "photo": (showImage ? options.photoShape : .full).rawValue,
            "align": alignmentClasses(options),
            "headline": content.headline.trimmingCharacters(in: .whitespacesAndNewlines),
            "subhead": options.showSubhead ? content.subhead.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            "byline": content.byline.trimmingCharacters(in: .whitespacesAndNewlines),
            "date": content.date.trimmingCharacters(in: .whitespacesAndNewlines),
        ]
        values["meta"] = values["byline"]! + values["date"]!
        if let logo = content.logo, let mime = ImageTools.sniffType(logo), mime != "image/svg+xml" {
            values["logo"] = ImageTools.dataURI(logo, mime: mime)
        } else {
            values["logoText"] = content.publicationName
        }
        if showImage, let image = content.image, let mime = ImageTools.sniffType(image), mime != "image/svg+xml" {
            values["image"] = ImageTools.dataURI(image, mime: mime)
            values["credit"] = options.showCredit ? content.credit.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        }

        let h = content.headlineFont, b = content.bodyFont
        let secondary = [("byline", content.bylineFont), ("date", content.dateFont),
                         ("credit", showImage && options.showCredit ? content.creditFont : nil)]
        var embedded = [h.css, b.css]
        var rules = [String]()
        for (name, font) in secondary {
            guard let font else { continue }
            if !font.css.isEmpty && !embedded.contains(font.css) { embedded.append(font.css) }
            rules.append("""
              --source-\(name)-font: "\(cssName(font.family))", var(--body-font);
              --\(name)-weight: \(font.weight);
              --\(name)-style: \(font.italic ? "italic" : "normal");
            """)
        }
        // These local assets belong to the loaded document, not the per-frame layout CSS.
        let assets: [(String, String)]
        switch options.treatment {
        case .none: assets = []
        case .torn: assets = [("paper", "clipping.png")]
        case .notebook: assets = [("binding", "binding.png")]
        case .photocopy: assets = [("fold", "fold-copy.png"), ("toner", "toner.png")]
        }
        if !assets.isEmpty { values["treatment"] = options.treatment.rawValue }
        if assets.contains(where: { $0.0 == "fold" }) { values["fold"] = "yes" }
        for (key, file) in assets {
            guard let data = try? Data(contentsOf: CardResources.url(file)) else {
                throw RenderError.templateMissing(file)
            }
            rules.append("--\(key): url(\"\(ImageTools.dataURI(data, mime: "image/png"))\");")
        }
        let fonts = """
            \(embedded.joined(separator: "\n"))
            :root {
              \(rules.joined(separator: "\n"))
              --headline-font: "\(cssName(h.family))", Georgia, "Times New Roman", serif;
              --headline-weight: \(max(1, min(1000, h.weight)));
              --headline-style: \(h.italic ? "italic" : "normal");
              --body-font: "\(cssName(b.family))", "Helvetica Neue", Helvetica, Arial, sans-serif;
              --body-weight: \(max(1, min(1000, b.weight)));
              --body-style: \(b.italic ? "italic" : "normal");
            }
            html:root {
              --photo-natural: \(String(format: "%.4f", photoRatio(showImage ? content.image : nil)));
            }
            """
        return Template.fill(template, values: values, raw: [
            "css": css, "fonts": fonts, "layoutCSS": layoutCSS(options, showImage: showImage)
        ])
    }

    private nonisolated static func alignmentClasses(_ options: CardOptions) -> String {
        options.alignments.sorted { $0.key.rawValue < $1.key.rawValue }
            .map { "align-\($0.key.rawValue)-\($0.value.rawValue)" }.joined(separator: " ")
    }

    private nonisolated static func layoutCSS(_ options: CardOptions, showImage: Bool) -> String {
        """
            html:root {
            \(overrides(options, showImage: showImage))
            }
            body.theme-\(options.theme.rawValue) {
            \(colorOverrides(options))
              --logo-edge-opacity: \(options.hasLightBackground ? "0.85" : "0");
            }
            \(offsets(options))
            """
    }

    private nonisolated static func colorOverrides(_ options: CardOptions) -> String {
        let palette = options.effectiveColors
        return ["card-bg", "text", "text-soft", "text-muted"].compactMap { key -> String? in
            guard let rgb = palette[key] else { return nil }
            return "--\(key): #" + String(format: "%06x", rgb & 0xffffff) + ";"
        }.joined(separator: "\n")
    }

    /// Fonts and sizes picked by hand, as CSS variables the template reads.
    private nonisolated static func overrides(_ options: CardOptions, showImage: Bool) -> String {
        var lines: [String] = []
        if let design = options.standardDesign {
            if let face = design.subheadFace {
                lines += [
                    "--subhead-font: \"\(cssName(face.family))\", var(--body-font);",
                    "--subhead-weight: \(face.weight);",
                    "--subhead-style: \(face.italic ? "italic" : "normal");"
                ]
            }
            let widePhoto = showImage && options.cardShape == .wide
            let cap = showImage ? design.photoMax + (widePhoto ? 0 : 4) : design.maxSize
            let subhead = design.subhead - (widePhoto ? 4 : (showImage ? 2 : 0))
            lines += [
                "--stack-gap: \(design.spacing)px;", "--subhead-wrap: balance;",
                "--preset-max: \(cap);", "--headline-leading: \(design.leading);",
                "--headline-tracking: \(design.tracking);", "--subhead-size: \(subhead)px;",
                "--meta-size: \(design.meta)px;", "--credit-size: \(design.credit)px;",
                "--byline-weight: \(design.body.family == "Helvetica Neue" ? 700 : 600);"
            ]
        }
        if let percent = options.sizes[.logo], percent.isFinite {
            let range = CardElement.logo.sizeRange
            let scale = min(max(percent, range.lowerBound), range.upperBound) / 100
            lines.append("--logo-scale: \(scale);")
        }
        for element in CardElement.text {
            if let size = options.sizes[element], size.isFinite {
                let range = element.sizeRange
                lines.append("--\(element.rawValue)-size\(element == .headline ? "-fixed" : ""): \(String(format: "%.1f", min(max(size, range.lowerBound), range.upperBound)))px;")
            }
            if !options.editorial, let family = options.fonts[element].map(cssName), !family.isEmpty {
                let fallback = element == .headline ? "Georgia, serif" : "\"Helvetica Neue\", Helvetica, Arial, sans-serif"
                lines.append("--\(element.rawValue)-font: \"\(family)\", \(fallback);")
            }
        }
        return lines.joined(separator: "\n  ")
    }

    /// Elements the person dragged: each is shifted from where the template puts it.
    private nonisolated static func offsets(_ options: CardOptions) -> String {
        options.offsets.filter { !$0.value.isZero && $0.value.x.isFinite && $0.value.y.isFinite }
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { ".layer-\($0.key.rawValue) { translate: \(String(format: "%.1f", $0.value.x))px \(String(format: "%.1f", $0.value.y))px; }" }
            .joined(separator: "\n")
    }

    /// Width divided by height of the article photo, so the template can show all of it.
    private nonisolated static func photoRatio(_ data: Data?) -> Double {
        guard let data, let image = ImageTools.cgImage(from: data), image.height > 0 else { return 1.5 }
        return min(max(Double(image.width) / Double(image.height), 0.4), 4)
    }

    /// Font names go into CSS, so keep only harmless characters.
    public nonisolated static func cssName(_ family: String) -> String {
        String(family.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == " " || $0 == "-" || $0 == "_"
        })
    }

    // MARK: - Web view

    private struct Fit: Decodable {
        var size: Int
        var droppedSubhead: Bool
        var truncated: Bool
        var rects: [String: [Double]]?
        var sizes: [String: Double]?
    }

    // Reuse the current page only when its text, embedded assets and visible
    // sections match. Layout CSS can change without decoding every asset again.
    private var document: (content: CardContent, options: CardOptions, fit: Fit)?

    private func load(_ content: CardContent, _ options: CardOptions) async throws -> Fit {
        let view = try await preparedWebView()
        let previous = document
        document = nil
        if let previous, previous.content == content,
           previous.options.treatment == options.treatment,
           previous.options.showImage == options.showImage,
           previous.options.showSubhead == options.showSubhead,
           previous.options.showCredit == options.showCredit {
            if previous.options == options {
                document = previous
                return previous.fit
            }
            let photo = options.showImage && content.image != nil
            let shape = "shape-\(options.cardShape.rawValue) photo-\((photo ? options.photoShape : .full).rawValue)"
            let theme = "theme-\(options.theme.rawValue) " + (photo ? "has-image" : "text-only")
            _ = try await view.callAsyncJavaScript("""
                document.documentElement.className = rootClasses;
                document.body.className = bodyClasses;
                document.getElementById('layout-css').textContent = css;
                document.body.style.removeProperty('--headline-lines');
                document.documentElement.style.removeProperty('--headline-size');
                const sub = document.getElementById('subhead');
                if (sub) sub.style.display = '';
                void document.body.offsetHeight;
                await document.fonts.ready;
                """, arguments: [
                    "rootClasses": shape + " " + Self.alignmentClasses(options),
                    "bodyClasses": theme + (options.logoShadow ? " logo-shadow" : ""),
                    "css": Self.layoutCSS(options, showImage: photo)
                ], contentWorld: .page)
            if options.cardShape != previous.options.cardShape { try await matchCanvas(view) }
        } else {
            try await loadPage(view, content, options)
        }
        let json = try await js(Self.fitScript) as? String ?? ""
        let fit = try JSONDecoder().decode(Fit.self, from: Data(json.utf8))
        document = (content, options, fit)
        return fit
    }

    private func loadPage(_ view: WKWebView, _ content: CardContent, _ options: CardOptions) async throws {
        let html = try Self.html(content, options: options)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            loading = c
            view.loadHTMLString(html, baseURL: nil)
        }
        try await matchCanvas(view)
        // Navigation completion does not guarantee that embedded images are ready to paint.
        // Wait for decoding before fitting the text and taking the first snapshot.
        let ready = try await view.callAsyncJavaScript("""
            const images = Array.from(document.images);
            // CSS masks and textures are absent from document.images. Decode both
            // before WebKit snapshots the first frame, when a pending mask hides the card.
            if (document.querySelector('.canvas.treated')) {
                const style = getComputedStyle(document.documentElement);
                for (const key of ['--paper', '--binding', '--toner', '--fold']) {
                    const value = style.getPropertyValue(key).trim();
                    if (!value) continue;
                    const image = new Image();
                    image.decoding = 'sync';
                    image.src = value.slice(4, -1).replace(/^["']|["']$/g, '');
                    images.push(image);
                }
            }
            await Promise.all([document.fonts.ready, ...images.map(async image => {
                try { await image.decode(); } catch {
                    // Some formats can already be displayed even if decode() rejects.
                }
            })]);
            return images.every(image => image.complete && image.naturalWidth > 0);
            """, contentWorld: .page)
        guard ready as? Bool == true else {
            throw RenderError.loadFailed("An image could not be decoded.")
        }
    }

    /// The template decides how big the card is (card.css sets the canvas per shape), so the
    /// web view is resized to the canvas before anything is measured or photographed.
    private func matchCanvas(_ view: WKWebView) async throws {
        let json = try await js("""
            (function(){var c=document.querySelector('.canvas');
            return JSON.stringify(c?[c.offsetWidth,c.offsetHeight]:[]);})()
            """) as? String ?? "[]"
        let size = (try? JSONDecoder().decode([Int].self, from: Data(json.utf8))) ?? []
        guard size.count == 2, (200...4000).contains(size[0]), (200...4000).contains(size[1]) else {
            throw RenderError.loadFailed("the template has no usable .canvas size")
        }
        pixelSize = (size[0] * Self.exportScale, size[1] * Self.exportScale)
        let points = NSSize(width: CGFloat(size[0]) * view.pageZoom, height: CGFloat(size[1]) * view.pageZoom)
        guard view.frame.size != points else { return }
        window?.setContentSize(points)
        view.frame = NSRect(origin: .zero, size: points)
        view.layoutSubtreeIfNeeded()
    }

    private func preparedWebView() async throws -> WKWebView {
        if let webView { return webView }
        if Self.blockNetwork == nil {
            let rules = ["^https?:", "^wss?:", "^ftp:", "^file:"]
                .map { #"{"trigger":{"url-filter":"\#($0)"},"action":{"type":"block"}}"# }
                .joined(separator: ",")
                .wrapped("[", "]")
            Self.blockNetwork = try? await WKContentRuleListStore.default()
                .compileContentRuleList(forIdentifier: "articlecard-block-network", encodedContentRuleList: rules)
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        if let rules = Self.blockNetwork { config.userContentController.add(rules) }

        // One CSS pixel becomes exactly two device pixels, whatever the screen's own scale.
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let size = NSSize(width: CGFloat(pixelSize.width) / scale, height: CGFloat(pixelSize.height) / scale)
        let view = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: config)
        view.navigationDelegate = self
        view.appearance = NSAppearance(named: .aqua)
        view.setValue(false, forKey: "drawsBackground")
        view.underPageBackgroundColor = .clear
        view.pageZoom = CGFloat(Self.exportScale) / scale

        // An off-screen window keeps WebKit painting without anything appearing on screen.
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.contentView = view
        self.window = window
        self.webView = view
        return view
    }

    private func snapshot(preview: Bool = false, paper: Bool) async throws -> CGImage {
        // WebKit can return a transparent frame while uploading a decoded CSS mask.
        // Only the paper and composite must be opaque at the center.
        for attempt in 0...3 {
            let image = try await capture(preview: preview)
            guard paper else { return image }
            let center = CGRect(x: image.width / 2, y: image.height / 2, width: 1, height: 1)
            if let pixel = image.cropping(to: center), RGBABitmap(pixel)?.pixels.last == 255 { return image }
            if attempt < 3 { try await Task.sleep(for: .milliseconds(20)) }
        }
        throw RenderError.snapshotFailed
    }

    private func capture(preview: Bool) async throws -> CGImage {
        guard let view = webView else { throw RenderError.snapshotFailed }
        let config = WKSnapshotConfiguration()
        let divisor = preview ? Self.exportScale : 1
        let width = pixelSize.width / divisor, height = pixelSize.height / divisor
        if preview { config.snapshotWidth = NSNumber(value: Double(view.bounds.width) / Double(divisor)) }
        config.rect = view.bounds
        config.afterScreenUpdates = true
        let image = try await view.takeSnapshot(configuration: config)
        var rect = NSRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { throw RenderError.snapshotFailed }
        if cg.width == width && cg.height == height { return cg }
        guard let fixed = ImageTools.resized(cg, width: width, height: height) else { throw RenderError.snapshotFailed }
        return fixed
    }

    private func js(_ script: String) async throws -> Any? {
        guard let view = webView else { throw RenderError.snapshotFailed }
        return try await view.evaluateJavaScript(script)
    }

    // MARK: - WKNavigationDelegate

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        // Only the template itself may load. Nothing in it can navigate anywhere.
        let url = navigationAction.request.url?.absoluteString ?? "about:blank"
        return (navigationAction.navigationType == .other && url == "about:blank") ? .allow : .cancel
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading?.resume()
        loading = nil
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loading?.resume(throwing: RenderError.loadFailed(error.localizedDescription))
        loading = nil
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loading?.resume(throwing: RenderError.loadFailed(error.localizedDescription))
        loading = nil
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loading?.resume(throwing: RenderError.loadFailed("the renderer stopped"))
        loading = nil
        document = nil
        self.webView = nil
        self.window = nil
    }

    // MARK: - One render at a time

    private func lock() async {
        if !locked { locked = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func unlock() {
        if waiters.isEmpty { locked = false } else { waiters.removeFirst().resume() }
    }

    // MARK: - Auto-fit

    /// Run by the app, not by the page. Shrinks the headline until it fits its line limit and
    /// the card, drops the subhead if space still runs out, then lets CSS truncate.
    private static let fitScript = #"""
    (function () {
      var root = document.documentElement, body = document.body;
      var h = document.getElementById('headline'), sub = document.getElementById('subhead');
      var main = document.querySelector('.main'), stack = document.querySelector('.stack');
      if (!h || !main || !stack) return JSON.stringify({ size: 0, droppedSubhead: false, truncated: false });
      var cs = getComputedStyle(body);
      var num = function (name, fallback) { var v = parseFloat(cs.getPropertyValue(name)); return isNaN(v) ? fallback : v; };
      var maxSize = num('--preset-max', num('--headline-max', 80)), minSize = num('--headline-min', 36), maxLines = num('--headline-lines', 4);
      var lines = function () {
        return Math.round(h.getBoundingClientRect().height / parseFloat(getComputedStyle(h).lineHeight));
      };
      var room = function () { var s = getComputedStyle(main); return main.clientHeight - parseFloat(s.paddingTop) - parseFloat(s.paddingBottom); };
      var fitsAt = function (size) {
        root.style.setProperty('--headline-size', size + 'px');
        return lines() <= maxLines && stack.offsetHeight <= room() + 0.5;
      };
      var search = function () {
        for (var s = maxSize; s >= minSize; s -= 2) { if (fitsAt(s)) return s; }
        return 0;
      };
      h.style.webkitLineClamp = 'none';
      var dropped = false, truncated = false;
      var size = search();
      if (!size && sub) { sub.style.display = 'none'; dropped = true; size = search(); }
      h.style.webkitLineClamp = '';
      if (!size) {
        size = minSize; truncated = true;
        root.style.setProperty('--headline-size', size + 'px');
        var n = maxLines;
        body.style.setProperty('--headline-lines', n);
        while (n > 1 && stack.offsetHeight > room() + 0.5) { n -= 1; body.style.setProperty('--headline-lines', n); }
      }
      // A size picked by hand is kept as asked: the headline takes as many lines as there is
      // room for, the subhead goes if it is in the way, and only then is the headline cut short.
      var fixed = num('--headline-size-fixed', 0);
      if (fixed > 0) {
        size = fixed; dropped = false;
        if (sub) sub.style.display = '';
        root.style.setProperty('--headline-size', size + 'px');
        h.style.webkitLineClamp = 'none';
        var natural = lines(), keep = natural;
        if (sub && stack.offsetHeight > room() + 0.5) { sub.style.display = 'none'; dropped = true; }
        h.style.webkitLineClamp = '';
        body.style.setProperty('--headline-lines', keep);
        while (keep > 1 && stack.offsetHeight > room() + 0.5) { keep -= 1; body.style.setProperty('--headline-lines', keep); }
        truncated = keep < natural;
      }
      var rects = {}, sizes = {};
      ['logo', 'headline', 'subhead', 'image', 'credit', 'meta'].forEach(function (id) {
        var e = document.querySelector('.layer-' + id);
        if (!e || getComputedStyle(e).display === 'none') return;
        // Empty text containers can still have padding and a nonzero layout box.
        if (!e.textContent.trim() && !e.querySelector('img')) return;
        var r = e.getBoundingClientRect();
        if (!r.width || !r.height) return;
        rects[id] = [r.left, r.top, r.width, r.height];
        sizes[id] = id === 'logo' ? (parseFloat(getComputedStyle(e).getPropertyValue('--logo-scale')) || 1) * 100
                                  : parseFloat(getComputedStyle(e).fontSize);
      });
      var card = document.querySelector('.card');
      if (card) { var c = card.getBoundingClientRect(); rects.card = [c.left, c.top, c.width, c.height]; }
      if (rects.image && rects.card && card.closest('.notebook')) {
        card.style.setProperty('--rule-offset', (rects.card[1] - rects.image[1]) + 'px');
      }
      return JSON.stringify({ size: Math.round(size), droppedSubhead: dropped, truncated: truncated, rects: rects, sizes: sizes });
    })()
    """#
}

private extension String {
    func wrapped(_ open: String, _ close: String) -> String { open + self + close }
}
