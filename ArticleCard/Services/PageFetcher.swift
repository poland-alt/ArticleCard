import AppKit
import WebKit

/// The raw facts read from a loaded page. `MetadataExtractor` turns this into an `Article`.
public struct PageSnapshot: Codable, Equatable, Sendable {
    public struct Font: Codable, Equatable, Sendable {
        public var family: String = ""
        public var weight: String = ""
        public var style: String = ""
    }
    public struct Logo: Codable, Equatable, Sendable {
        public var kind: String = ""
        public var url: String = ""
        public var svg: String = ""
        public var width: Double = 0
        public var height: Double = 0
    }

    public var url: String = ""
    public var title: String = ""
    public var jsonLD: [String] = []
    public var meta: [String: [String]] = [:]
    public var h1: String = ""
    public var deck: String = ""
    public var bylineText: String = ""
    public var bylineNames: [String] = []
    public var timeDatetime: String = ""
    public var timeText: String = ""
    public var headlineFont = Font()
    public var deckFont = Font()
    public var bodyFont = Font()
    public var bylineFont: Font?
    public var dateFont: Font?
    public var creditFont: Font?
    public var imageURL: String = ""
    public var imageCredit: String = ""
    public var imageCaption: String = ""
    public var logos: [Logo] = []
    public var leadText: String = ""
    public var statusCode: Int = 0
    public var siteMessage: String?

    public init() {}
}

public enum FetchError: LocalizedError, Equatable {
    case invalidLink(LinkError)
    case timedOut
    case pageMessage(String)
    case missingMetadata
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidLink(let e): return e.errorDescription
        case .timedOut: return "The page took too long to load."
        case .pageMessage(let message): return message
        case .missingMetadata: return "The page loaded, but Article Card couldn’t find an article title or metadata."
        case .failed(let why): return "The page could not be loaded: \(why)"
        }
    }

    /// Whether typing the fields in by hand is the sensible next step.
    public var suggestsManual: Bool {
        if case .invalidLink = self { return false }
        return true
    }
}

/// Loads an article in an isolated, throw-away WebKit view and reads facts out of it.
///
/// The view keeps nothing on disk, has no script bridge into the app, cannot open
/// windows, download files or ask for permissions, and is discarded after each fetch.
@MainActor
public final class PageFetcher: NSObject, WKNavigationDelegate, WKUIDelegate {
    public nonisolated static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15"

    private var webView: WKWebView?
    private var window: NSWindow?
    private var finished = false
    private var committed = false
    private var failure: FetchError?
    private var statusCode = 0
    private static var blockPrivate: WKContentRuleList?
    private static var blockAll: WKContentRuleList?

    public override init() { super.init() }

    // MARK: - Public

    public func fetch(_ url: URL, timeout: TimeInterval = 30) async throws -> PageSnapshot {
        do { try await Task.detached { try HostSafety.validate(url) }.value }
        catch let e as LinkError { throw FetchError.invalidLink(e) }

        let view = await makeWebView(live: true)
        defer { tearDown() }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        view.load(request)

        let deadline = Date().addingTimeInterval(timeout)
        while !finished && failure == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        if let failure, !committed { throw failure }
        if !finished && !committed { throw FetchError.timedOut }

        // Let late scripts settle, then read. Re-read while the page is still empty.
        try await Task.sleep(nanoseconds: 1_200_000_000)
        var snapshot = try await read(view)
        let settleDeadline = min(deadline.addingTimeInterval(4), Date().addingTimeInterval(6))
        // Structured metadata can arrive before the styled headline.
        let headlineDeadline = Date().addingTimeInterval(1.4)
        while snapshot.h1.isEmpty && Date() < settleDeadline &&
                (snapshot.jsonLD.isEmpty || Date() < headlineDeadline) {
            try await Task.sleep(nanoseconds: 700_000_000)
            snapshot = try await read(view)
        }
        snapshot.statusCode = statusCode
        if let error = Self.pageError(snapshot) { throw error }
        return snapshot
    }

    /// Reads a saved page (a test fixture). Page scripts cannot run and nothing is fetched.
    public func snapshot(html: String, baseURL: URL) async throws -> PageSnapshot {
        let view = await makeWebView(live: false)
        defer { tearDown() }
        // A content-security policy stops every page script but, unlike switching JavaScript
        // off, leaves the structured-data <script> blocks in the document to be read.
        let policy = #"<meta http-equiv="Content-Security-Policy" content="script-src 'none'; object-src 'none'; frame-src 'none'">"#
        view.loadHTMLString(policy + html, baseURL: baseURL)
        let deadline = Date().addingTimeInterval(15)
        while !finished && failure == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        if let failure { throw failure }
        var snapshot = try await read(view)
        snapshot.url = baseURL.absoluteString
        snapshot.statusCode = 200
        return snapshot
    }

    /// A trimmed copy of the current article page, small enough to keep as a test fixture.
    public func fixtureHTML(_ url: URL, timeout: TimeInterval = 30) async throws -> String {
        try await Task.detached { try HostSafety.validate(url) }.value
        let view = await makeWebView(live: true)
        defer { tearDown() }
        view.load(URLRequest(url: url))
        let deadline = Date().addingTimeInterval(timeout)
        while !finished && failure == nil && Date() < deadline { try await Task.sleep(nanoseconds: 150_000_000) }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        return try await view.evaluateJavaScript(Self.fixtureScript) as? String ?? ""
    }

    static func pageError(_ s: PageSnapshot) -> FetchError? {
        let host = URL(string: s.url)?.host ?? "Website"
        let status = s.statusCode
        let title = s.title.lowercased()
        let walls = ["access denied", "just a moment", "attention required", "are you a robot", "captcha",
                     "pardon our interruption", "unusual activity", "access to this page has been denied",
                     "verify you are human", "robot check", "403 forbidden", "request blocked", "security check"]
        let challenge = walls.contains { title.contains($0) }
        let hasMetadata = !s.jsonLD.isEmpty || s.meta["og:title"]?.first?.isEmpty == false
        // A page can contain an unrelated alert alongside a perfectly usable article.
        if status < 400 && !challenge && (hasMetadata || !s.h1.isEmpty) { return nil }
        let httpError = status >= 400
        let summary = httpError ? "HTTP \(status) · \(HTTPURLResponse.localizedString(forStatusCode: status))" : ""
        let candidates = [s.siteMessage ?? "", httpError ? s.h1 : "", httpError || challenge ? s.title : ""]
        for candidate in candidates {
            let text = candidate.prefix(600)
                .replacingOccurrences(of: #"[\p{Cc}\p{Cf}\s]+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.lowercased() != host.lowercased() else { continue }
            let quote = text.count > 180 ? String(text.prefix(179)) + "…" : text
            let source = httpError ? "\(host) · \(summary)" : host
            return .pageMessage("\(source)\n“\(quote)”")
        }
        return httpError ? .pageMessage("\(host) · \(summary)") : .missingMetadata
    }

    // MARK: - Web view

    private func makeWebView(live: Bool) async -> WKWebView {
        finished = false; committed = false; failure = nil; statusCode = 0
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.suppressesIncrementalRendering = true
        if live {
            if Self.blockPrivate == nil {
                // Belt and braces: keep page sub-requests away from this Mac and private networks.
                let filters = [#"^https?://localhost[:/]"#, #"^https?://127\\."#, #"^https?://10\\."#, #"^https?://192\\.168\\."#,
                               #"^https?://169\\.254\\."#, #"^https?://172\\.1[6-9]\\."#, #"^https?://172\\.2[0-9]\\."#,
                               #"^https?://172\\.3[01]\\."#, #"^https?://0\\."#, #"^https?://\\["#, #"^file:"#, #"^ftp:"#]
                let rules = "[" + filters.map { #"{"trigger":{"url-filter":"\#($0)"},"action":{"type":"block"}}"# }.joined(separator: ",") + "]"
                Self.blockPrivate = try? await WKContentRuleListStore.default()
                    .compileContentRuleList(forIdentifier: "articlecard-block-private", encodedContentRuleList: rules)
            }
            if let rules = Self.blockPrivate { config.userContentController.add(rules) }
        } else {
            if Self.blockAll == nil {
                let filters = ["^https?:", "^wss?:", "^ftp:", "^file:"]
                let rules = "[" + filters.map { #"{"trigger":{"url-filter":"\#($0)"},"action":{"type":"block"}}"# }.joined(separator: ",") + "]"
                Self.blockAll = try? await WKContentRuleListStore.default()
                    .compileContentRuleList(forIdentifier: "articlecard-block-all", encodedContentRuleList: rules)
            }
            if let rules = Self.blockAll { config.userContentController.add(rules) }
        }

        let frame = NSRect(x: 0, y: 0, width: 1280, height: 1600)
        let view = WKWebView(frame: frame, configuration: config)
        view.customUserAgent = Self.userAgent
        view.appearance = NSAppearance(named: .aqua)       // always read the site's light design
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = false
        view.allowsLinkPreview = false

        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: frame.width, height: frame.height),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.contentView = view
        self.window = window
        self.webView = view
        return view
    }

    private func tearDown() {
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        window?.contentView = nil
        webView = nil
        window = nil
    }

    private func read(_ view: WKWebView) async throws -> PageSnapshot {
        guard let json = try await view.evaluateJavaScript(Self.readScript) as? String else {
            throw FetchError.failed("the page could not be read")
        }
        do { return try JSONDecoder().decode(PageSnapshot.self, from: Data(json.utf8)) }
        catch { throw FetchError.failed("the page could not be read") }
    }

    // MARK: - WKNavigationDelegate

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        if navigationAction.shouldPerformDownload { return .cancel }
        guard let frame = navigationAction.targetFrame else { return .cancel }          // new windows and pop-ups
        guard let url = navigationAction.request.url else { return .cancel }
        let scheme = url.scheme?.lowercased() ?? ""
        if !frame.isMainFrame {
            return (scheme == "http" || scheme == "https" || scheme == "about") ? .allow : .cancel
        }
        if scheme == "about" { return .allow }
        let ok = await Task.detached { (try? HostSafety.validate(url)) != nil }.value
        if !ok {
            failure = .invalidLink(scheme == "http" || scheme == "https" ? .privateAddress : .notWebLink)
            return .cancel
        }
        return .allow
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse {
            statusCode = http.statusCode
        }
        return navigationResponse.canShowMIMEType ? .allow : .cancel                    // no downloads
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { committed = true }
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if failure == nil { failure = .failed(error.localizedDescription) }
        finished = true
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let ns = error as NSError
        if failure == nil {
            failure = ns.code == NSURLErrorTimedOut ? .timedOut : .failed(error.localizedDescription)
        }
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if failure == nil { failure = .failed("the page stopped responding") }
        finished = true
    }

    // MARK: - WebCrypto key

    /// WebKit normally stores a "WebCrypto Master Key" for the app in the login keychain the
    /// first time a page uses browser cryptography, and macOS may prompt for it. Nothing here
    /// outlives a fetch, so hand WebKit a throw-away key and keep the keychain out of it.
    /// (These two delegate methods are WebKit's own hooks for this; they are not in the public headers.)
    private let throwawayKey: Data = {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }()

    @objc(_webCryptoMasterKeyForWebView:)
    func webCryptoMasterKey(for webView: WKWebView) -> NSData { throwawayKey as NSData }

    @objc(_webCryptoMasterKeyForWebView:completionHandler:)
    func webCryptoMasterKey(for webView: WKWebView, completionHandler: @escaping (NSData?) -> Void) {
        completionHandler(throwawayKey as NSData)
    }

    // MARK: - WKUIDelegate: no pop-ups, no dialogs, no permission prompts

    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    public func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                        initiatedByFrame frame: WKFrameInfo) async {}

    public func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                        initiatedByFrame frame: WKFrameInfo) async -> Bool { false }

    public func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                        initiatedByFrame frame: WKFrameInfo) async -> String? { nil }

    public func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                        initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision { .deny }

    public func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
                        initiatedByFrame frame: WKFrameInfo) async -> WKPermissionDecision { .deny }

    // MARK: - Scripts (run by the app in the page; they return plain JSON text)

    static let readScript = #"""
    (function () {
      var abs = function (u) { try { return new URL(u, document.baseURI).href; } catch (e) { return ''; } };
      var clean = function (s) { return (s || '').replace(/\s+/g, ' ').trim(); };
      var txt = function (e) { return e ? clean(e.innerText || e.textContent) : ''; };
      var vis = function (e) {
        if (!e) return false;
        var r = e.getBoundingClientRect(), cs = getComputedStyle(e);
        return r.width > 0 && r.height > 0 && cs.visibility !== 'hidden' && cs.display !== 'none';
      };
      var font = function (e) {
        if (!e) return { family: '', weight: '', style: '' };
        // A heading may wrap its entire text in an italic span or a bold link.
        while (e.childElementCount === 1 && txt(e.firstElementChild) === txt(e)) e = e.firstElementChild;
        var cs = getComputedStyle(e);
        return { family: cs.fontFamily || '', weight: String(cs.fontWeight || ''), style: cs.fontStyle || '' };
      };
      var out = { url: location.href, title: clean(document.title), jsonLD: [], meta: {}, h1: '', deck: '',
        bylineText: '', bylineNames: [], timeDatetime: '', timeText: '', headlineFont: font(null), deckFont: font(null),
        bodyFont: font(null), imageURL: '', imageCredit: '', imageCaption: '', logos: [], leadText: '', statusCode: 0 };

      document.querySelectorAll('script[type="application/ld+json"]').forEach(function (s) {
        if (out.jsonLD.length < 30) out.jsonLD.push((s.textContent || '').slice(0, 400000));
      });
      document.querySelectorAll('meta').forEach(function (m) {
        var k = (m.getAttribute('property') || m.getAttribute('name') || m.getAttribute('itemprop') || '').toLowerCase().trim();
        var v = clean(m.getAttribute('content'));
        if (!k || !v || k.length > 80) return;
        (out.meta[k] = out.meta[k] || []).push(v.slice(0, 2000));
      });

      // Headline: the biggest visible h1, preferring one inside the article.
      var h1s = Array.prototype.slice.call(document.querySelectorAll('h1')).filter(function (e) { return txt(e).length > 3; });
      var visible = h1s.filter(vis);
      var pool = visible.length ? visible : h1s;
      var inside = pool.filter(function (e) { return e.closest('article, main, [role="main"]'); });
      if (inside.length) pool = inside;
      var h1 = null, best = -1;
      pool.forEach(function (e) { var s = parseFloat(getComputedStyle(e).fontSize) || 0; if (s > best) { best = s; h1 = e; } });
      // Substack show pages put the episode title in an h2. Only use the
      // labeled pair in the episode header, never an arbitrary section h2.
      var episodeTitle = document.querySelector('article .dt-post-show-heading > h2.dt-post-show-title');
      if (episodeTitle && vis(episodeTitle) && txt(episodeTitle)) h1 = episodeTitle;
      var scope = (h1 && (h1.closest('article') || h1.closest('main') || h1.closest('[role="main"]'))) || document.body;
      if (h1) { out.h1 = txt(h1); out.headlineFont = font(h1); }

      var after = function (a, b) { return !!(a.compareDocumentPosition(b) & 4); };  // b comes after a
      var paras = Array.prototype.slice.call(scope.querySelectorAll('p')).filter(function (p) {
        return (!h1 || after(h1, p)) && txt(p).length > 140;
      });
      var firstPara = paras[0] || null;
      out.leadText = paras.slice(0, 4).map(txt).join('\n').slice(0, 1500);
      out.bodyFont = font(firstPara || scope.querySelector('p') || document.body);

      // Deck / standfirst: the first matching element below the headline and above the body.
      var deckSel = '[data-testid*="subhead" i],[data-testid*="dek" i],[data-testid*="standfirst" i],[data-testid*="summary" i],' +
        '[data-gu-name="standfirst"],[class*="subhead" i],[class*="sub-head" i],[class*="standfirst" i],[class*="dek" i],' +
        '[class*="deck" i],[class*="subtitle" i],[class*="sub-title" i],[class*="summary" i],[class*="excerpt" i],' +
        '[itemprop="description"],[itemprop="alternativeHeadline"],h2';
      if (h1) {
        var c = h1.parentElement, deck = null;
        if (h1 === episodeTitle) {
          // Explicit subtitles can be shorter than 25 characters or long enough
          // to be mistaken for the first body paragraph.
          var subtitle = c.querySelector('p.dt-post-show-subtitle');
          if (subtitle && vis(subtitle) && txt(subtitle)) deck = subtitle;
        }
        for (var i = 0; i < 4 && c && !deck; i++, c = c.parentElement) {
          var found = c.querySelectorAll(deckSel);
          for (var j = 0; j < found.length; j++) {
            var e = found[j];
            if (e.contains(h1) || h1.contains(e) || !after(h1, e)) continue;
            if (firstPara && (e === firstPara || !after(e, firstPara) || e.contains(firstPara))) continue;
            if (e.closest('figure, figcaption, nav, aside, form, button')) continue;
            var t = txt(e);
            if (t.length >= 25 && t.length <= 420 && vis(e)) { deck = e; break; }
          }
          if (c === scope) break;
        }
        if (deck) { out.deck = txt(deck); out.deckFont = font(deck); }
      }

      // Byline
      var bySel = '[data-testid*="byline" i],[class*="byline" i],[itemprop="author"],[rel="author"],[class*="author-name" i],' +
        '[class*="authors" i],[class*="contributor" i]';
      var bys = scope.querySelectorAll(bySel), by = null;
      for (var b = 0; b < bys.length; b++) {
        var bt = txt(bys[b]);
        if (bt.length >= 3 && bt.length <= 220 && vis(bys[b]) && !bys[b].closest('figure, figcaption, footer, aside')) { by = bys[b]; break; }
      }
      if (by) {
        out.bylineText = txt(by);
        var names = by.matches('a,[itemprop="name"]') ? [by] : by.querySelectorAll('a[href*="author" i],a[href*="/by/" i],a[href*="people" i],a[href*="staff" i],a[href*="profile" i],a[rel="author"],[itemprop="name"]');
        out.bylineFont = font(names[0] || by);
        Array.prototype.forEach.call(names, function (n) {
          var t = txt(n);
          if (t.length > 2 && t.length < 60 && out.bylineNames.indexOf(t) < 0) out.bylineNames.push(t);
        });
      }

      var time = scope.querySelector('time[datetime]') || document.querySelector('article time[datetime], main time[datetime]') || scope.querySelector('time');
      if (time) { out.dateFont = font(time); out.timeDatetime = time.getAttribute('datetime') || ''; out.timeText = txt(time); }

      // Lead image and its credit
      var imgs = scope.querySelectorAll('figure img, picture img, [class*="lead" i] img, [class*="hero" i] img, [class*="featured" i] img');
      for (var k = 0; k < imgs.length; k++) {
        var img = imgs[k], src = img.currentSrc || img.src || '';
        if (!/^https?:/i.test(abs(src))) continue;
        var r = img.getBoundingClientRect();
        var w = img.naturalWidth || r.width;
        if (w && w < 300) continue;
        if (r.width && r.width < 250) continue;
        if (img.closest('nav, aside, footer, [class*="related" i], [class*="promo" i], [class*="author" i], [class*="byline" i], [class*="avatar" i]')) continue;
        out.imageURL = abs(src);
        var fig = img.closest('figure') || img.parentElement;
        if (fig) {
          var cr = fig.querySelector('[class*="credit" i],[data-testid*="credit" i],[itemprop="copyrightHolder"],[itemprop="creditText"],[class*="photographer" i],[class*="attribution" i],[class*="source" i]');
          out.creditFont = font(cr || fig.querySelector('figcaption'));
          out.imageCredit = txt(cr).slice(0, 200);
          out.imageCaption = txt(fig.querySelector('figcaption')).slice(0, 600);
        }
        break;
      }

      // Logo candidates
      var hex = function (c) {
        var m = /^rgba?\(\s*([\d.]+)[,\s]+([\d.]+)[,\s]+([\d.]+)(?:[,\s\/]+([\d.]+))?\s*\)$/.exec(c || '');
        if (!m) return c;
        if (m[4] !== undefined && parseFloat(m[4]) === 0) return 'none';
        return '#' + [m[1], m[2], m[3]].map(function (n) { return ('0' + Math.round(parseFloat(n)).toString(16)).slice(-2); }).join('');
      };
      var serialise = function (svg) {
        var r = svg.getBoundingClientRect();
        var copy = svg.cloneNode(true);
        var src = [svg].concat(Array.prototype.slice.call(svg.querySelectorAll('*')));
        var dst = [copy].concat(Array.prototype.slice.call(copy.querySelectorAll('*')));
        var shapes = { path: 1, rect: 1, circle: 1, ellipse: 1, polygon: 1, polyline: 1, line: 1, text: 1, tspan: 1, use: 1 };
        for (var i = 0; i < src.length; i++) {
          var tag = src[i].tagName.toLowerCase();
          if (shapes[tag]) {
            var cs = getComputedStyle(src[i]);
            if (cs.fill) dst[i].style.fill = hex(cs.fill);
            if (cs.stroke && cs.stroke !== 'none') dst[i].style.stroke = hex(cs.stroke);
            if (cs.display === 'none' || cs.visibility === 'hidden') dst[i].style.display = 'none';
          }
          dst[i].removeAttribute('class');
        }
        Array.prototype.slice.call(copy.querySelectorAll('script, foreignObject, style, title, desc, a')).forEach(function (n) {
          if (n.tagName.toLowerCase() === 'a') { while (n.firstChild) n.parentNode.insertBefore(n.firstChild, n); }
          n.remove();
        });
        var bad = false;
        Array.prototype.slice.call(copy.querySelectorAll('use')).forEach(function (u) {
          var href = u.getAttribute('href') || u.getAttribute('xlink:href') || '';
          if (href.charAt(0) !== '#') { bad = true; return; }
          var id = href.slice(1);
          if (copy.querySelector('[id="' + id.replace(/"/g, '') + '"]')) return;
          var target = document.getElementById(id);
          if (!target) { bad = true; return; }
          var defs = copy.querySelector('defs');
          if (!defs) { defs = document.createElementNS('http://www.w3.org/2000/svg', 'defs'); copy.insertBefore(defs, copy.firstChild); }
          defs.appendChild(target.cloneNode(true));
        });
        if (bad) return '';
        if (!copy.getAttribute('viewBox')) {
          var vw = parseFloat(svg.getAttribute('width')) || r.width, vh = parseFloat(svg.getAttribute('height')) || r.height;
          copy.setAttribute('viewBox', '0 0 ' + vw + ' ' + vh);
        }
        copy.setAttribute('width', Math.max(1, Math.round(r.width)));
        copy.setAttribute('height', Math.max(1, Math.round(r.height)));
        copy.removeAttribute('style');
        copy.setAttribute('xmlns', 'http://www.w3.org/2000/svg');
        var s = new XMLSerializer().serializeToString(copy);
        return s.length < 300000 ? s : '';
      };
      var home = ['/', location.origin, location.origin + '/'];
      var isHome = function (a) { return a && home.indexOf(a.getAttribute('href')) >= 0; };
      var logoish = function (e) {
        for (var n = e, d = 0; n && d < 5; n = n.parentElement, d++) {
          var sig = ((n.getAttribute && (n.getAttribute('class') || '')) + ' ' + (n.id || '') + ' ' +
            ((n.getAttribute && (n.getAttribute('aria-label') || '')) || '') + ' ' + ((n.getAttribute && (n.getAttribute('data-testid') || '')) || '')).toLowerCase();
          if (/logo|masthead|wordmark|brand|nameplate/.test(sig)) return true;
          if (n.tagName === 'A' && isHome(n)) return true;
        }
        return false;
      };
      var seen = {};
      var top = function (e) { var r = e.getBoundingClientRect(); return r.top + window.scrollY; };
      Array.prototype.slice.call(document.querySelectorAll('header svg, [class*="masthead" i] svg, [class*="header" i] svg, nav svg, a[class*="logo" i] svg'))
        .filter(function (s) { var r = s.getBoundingClientRect(); return vis(s) && r.width >= 48 && r.height >= 10 && r.width / r.height >= 1.2 && top(s) < 600 && logoish(s) && !s.closest('svg svg'); })
        .sort(function (a, b) { return b.getBoundingClientRect().width - a.getBoundingClientRect().width; })
        .slice(0, 3).forEach(function (s) {
          var r = s.getBoundingClientRect(), markup = serialise(s);
          if (markup && !seen[markup]) { seen[markup] = 1; out.logos.push({ kind: 'inlineSVG', url: '', svg: markup, width: r.width, height: r.height }); }
        });
      Array.prototype.slice.call(document.querySelectorAll('header img, [class*="masthead" i] img, [class*="header" i] img, nav img, a[class*="logo" i] img'))
        .filter(function (i) { var r = i.getBoundingClientRect(); return vis(i) && r.width >= 48 && top(i) < 600 && (logoish(i) || /logo/i.test(i.getAttribute('src') || '') || /logo/i.test(i.alt || '')); })
        .slice(0, 3).forEach(function (i) {
          var u = abs(i.currentSrc || i.src);
          if (/^https?:/i.test(u) && !seen[u]) { seen[u] = 1; out.logos.push({ kind: 'headerImage', url: u, svg: '', width: i.naturalWidth || 0, height: i.naturalHeight || 0 }); }
        });
      Array.prototype.slice.call(document.querySelectorAll('link[rel~="apple-touch-icon"], link[rel~="apple-touch-icon-precomposed"]')).forEach(function (l) {
        var u = abs(l.getAttribute('href')), size = parseFloat((l.getAttribute('sizes') || '').split('x')[0]) || 0;
        if (/^https?:/i.test(u) && !seen[u]) { seen[u] = 1; out.logos.push({ kind: 'touchIcon', url: u, svg: '', width: size, height: size }); }
      });
      Array.prototype.slice.call(document.querySelectorAll('link[rel~="icon"]')).forEach(function (l) {
        var u = abs(l.getAttribute('href')), size = parseFloat((l.getAttribute('sizes') || '').split('x')[0]) || 0;
        if (/^https?:/i.test(u) && !seen[u]) { seen[u] = 1; out.logos.push({ kind: 'favicon', url: u, svg: '', width: size, height: size }); }
      });
      // Read visible error notices as plain text. Never dump the response body.
      var notices = document.querySelectorAll(
        '[role="alert"],.error-message,#error-message,.error-description,[data-testid="error-message"],' +
        '.alert-danger,.alert-error,yt-alert-renderer yt-formatted-string,.ytp-error-content-wrap-reason');
      for (var notice of notices) {
        if (!vis(notice) || notice.closest('form, nav, footer, aside')) continue;
        var message = clean(notice.innerText);
        if (message) { out.siteMessage = message.slice(0, 600); break; }
      }
      return JSON.stringify(out);
    })()
    """#

    /// Strips a page down to its metadata and article header so it can be saved as a small fixture.
    static let fixtureScript = #"""
    (function () {
      var doc = document.documentElement.cloneNode(true);
      var kill = function (sel) { Array.prototype.slice.call(doc.querySelectorAll(sel)).forEach(function (n) { n.remove(); }); };
      kill('script:not([type="application/ld+json"]), style, link[rel="stylesheet"], link[rel="preload"], link[rel="modulepreload"], link[rel="prefetch"], link[rel="dns-prefetch"], link[rel="preconnect"], iframe, noscript, template, video, audio, form, dialog');
      var ps = Array.prototype.slice.call(doc.querySelectorAll('p'));
      var kept = 0;
      ps.forEach(function (p) { if ((p.textContent || '').length > 140) { kept++; if (kept > 2) p.remove(); else p.textContent = p.textContent.slice(0, 200); } });
      Array.prototype.slice.call(doc.querySelectorAll('ul, ol')).forEach(function (l) { if (l.children.length > 6 && !l.closest('header')) l.remove(); });
      Array.prototype.slice.call(doc.querySelectorAll('*')).forEach(function (n) {
        Array.prototype.slice.call(n.attributes).forEach(function (a) {
          if (/^on/i.test(a.name) || a.name === 'style' || a.name === 'srcset' || a.name === 'sizes' || (a.value.length > 600 && a.name !== 'content' && a.name !== 'd')) n.removeAttribute(a.name);
        });
      });
      Array.prototype.slice.call(doc.querySelectorAll('img')).forEach(function (i) { if ((i.getAttribute('src') || '').indexOf('data:') === 0) i.removeAttribute('src'); });
      return '<!DOCTYPE html>\n' + doc.outerHTML.replace(/<!--[\s\S]*?-->/g, '').replace(/\n\s*\n+/g, '\n');
    })()
    """#
}
