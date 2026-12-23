import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ArticleCardCore

/// The app's state. Views read it and call its methods; it calls Services and holds Models.
/// Nothing here fetches or parses by itself.
@MainActor
final class AppModel: ObservableObject {
    // The card being made
    @Published var link = ""
    @Published private(set) var card: PreparedCard?
    @Published private(set) var options = CardOptions()
    @Published private(set) var isManual = false

    @Published private(set) var cardID = UUID()

    // Preview
    @Published private(set) var preview: NSImage?
    /// Where each element sits in the preview and how big its text is, from the last render.
    @Published private(set) var elementRects: [CardElement: CGRect] = [:]
    @Published private(set) var cardRect = CGRect.zero
    @Published private(set) var elementSizes: [CardElement: Double] = [:]
    @Published private(set) var canvasSize = CGSize(width: 1600, height: 900)
    @Published private(set) var previewFile: URL?
    @Published private(set) var isLoading = false
    @Published private(set) var isExporting = false
    @Published private(set) var status = ""

    // Inline messages, shown next to the field with the problem
    @Published private(set) var linkMessage = ""
    @Published private(set) var offerManual = false
    @Published private(set) var logoMessages: [String] = []
    @Published private(set) var headlineMessage = ""
    @Published private(set) var subheadMessage = ""
    @Published private(set) var libraryMessage = ""

    // Library
    @Published private(set) var publications: [Publication] = []
    @Published var selection: String?
    @Published var removalCandidate: Publication?
    @Published var showingAddPublication = false

    let pipeline = CardPipeline()
    /// The app's own undo history. The window's would lose Command-Z to whichever text field
    /// has the keyboard, so Undo and Redo in the Edit menu always come here instead.
    let undoManager: UndoManager? = UndoManager()

    var undoTitle: String { undoManager?.undoMenuItemTitle ?? "Undo" }
    var redoTitle: String { undoManager?.redoMenuItemTitle ?? "Redo" }
    var canUndo: Bool { undoManager?.canUndo ?? false }
    var canRedo: Bool { undoManager?.canRedo ?? false }

    func undo() {
        NSApp.keyWindow?.makeFirstResponder(nil)        // finish any typing first
        lastEdit = nil
        undoManager?.undo()
        objectWillChange.send()
    }

    func redo() {
        NSApp.keyWindow?.makeFirstResponder(nil)
        lastEdit = nil
        undoManager?.redo()
        objectWillChange.send()
    }
    private var renderTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var lastEdit: (field: String, at: Date)?
    private var ignoreNextLinkChange = false

    var library: LogoLibrary { pipeline.library }
    var hasCard: Bool { card != nil }
    var canExport: Bool { card != nil && !(card?.article.headline.isEmpty ?? true) && !isLoading && !isExporting }
    var canSaveToLibrary: Bool { (card?.hasUnsavedLibraryData ?? false) && Domain.isValid(card?.article.domain ?? "") }

    init() {
        publications = library.publications
    }

    // MARK: - Starting a card

    /// Called when the link field changes. A whole link arriving at once is a paste: load it.
    func linkEdited(from old: String, to new: String) {
        if ignoreNextLinkChange { ignoreNextLinkChange = false; return }
        linkMessage = ""
        offerManual = false
        let grewAtOnce = abs(new.count - old.count) > 8
        if grewAtOnce, CardPipeline.parseLink(new) != nil { load() }
    }

    func pasteLink() {
        guard let text = NSPasteboard.general.string(forType: .string) ?? NSPasteboard.general.string(forType: .URL) else { return }
        start(with: text)
    }

    func start(with text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        ignoreNextLinkChange = link != trimmed
        link = trimmed
        load()
    }

    func load() {
        guard let url = CardPipeline.parseLink(link) else {
            linkMessage = link.isEmpty ? "Paste an article link." : "That is not a link the app accepts. Only public http and https links work."
            offerManual = false
            return
        }
        loadTask?.cancel()
        linkMessage = ""
        offerManual = false
        isLoading = true
        status = "Loading the page…"
        pipeline.aiFallback = AppSettings.neverUseAI ? nil : .standard()
        loadTask = Task {
            defer { if !Task.isCancelled { isLoading = false } }
            do {
                let prepared = try await pipeline.prepare(url)
                guard !Task.isCancelled else { return }
                adopt(prepared, manual: false)
                status = prepared.aiProvider.map { "Some fields were filled by the \($0). Check them before exporting." } ?? ""
                if let pub = prepared.publication { selection = pub.domain }
            } catch is CancellationError {
            } catch let error as FetchError {
                guard !Task.isCancelled else { return }
                status = ""
                linkMessage = error.localizedDescription
                offerManual = error.suggestsManual
            } catch {
                guard !Task.isCancelled else { return }
                status = ""
                linkMessage = error.localizedDescription
                offerManual = true
            }
        }
    }

    /// Manual mode: skip fetching and type the fields in. A saved logo and fonts still apply.
    func startManual(domain: String? = nil) {
        loadTask?.cancel()
        isLoading = true
        if domain != nil { link = "" }
        loadTask = Task {
            let prepared = await pipeline.prepareManual(link: CardPipeline.parseLink(link), domain: domain)
            guard !Task.isCancelled else { return }
            adopt(prepared, manual: true)
            isLoading = false
            linkMessage = ""
            offerManual = false
            status = ""
        }
    }

    private func adopt(_ prepared: PreparedCard, manual: Bool) {
        cardID = UUID()
        lastEdit = nil
        preview = nil
        previewFile = nil
        elementRects = [:]
        customLogoError = ""
        card = prepared
        isManual = manual
        var fresh = CardOptions()
        typographyDomain = prepared.article.domain
        if let saved = savedTypography {
            fresh.editorial = saved.editorial
            fresh.standardStyle = saved.standardStyle
            fresh.fonts = saved.fonts.filter { Self.fontFamilies.contains($0.value) }
        }
        fresh.theme = options.theme
        fresh.cardShape = options.cardShape          // format choices carry over to the next article
        fresh.photoShape = options.photoShape
        fresh.alignments = options.alignments
        inspector = .content
        selectedElement = nil
        fresh.showSubhead = true
        fresh.showImage = prepared.image != nil
        fresh.showCredit = true
        options = fresh
        undoManager?.removeAllActions()
        scheduleRender(immediately: true)
    }

    /// Cancel: stop loading, or clear the card.
    func cancel() {
        if isLoading {
            loadTask?.cancel()
            isLoading = false
            status = ""
            return
        }
        renderTask?.cancel()
        liveRendering = false
        card = nil
        preview = nil
        previewFile = nil
        link = ""
        status = ""
        linkMessage = ""
        offerManual = false
        logoMessages = []
        headlineMessage = ""
        subheadMessage = ""
        undoManager?.removeAllActions()
    }

    // MARK: - Editing (every change redraws the preview and can be undone)

    func field(_ name: String) -> Binding<String> {
        Binding(get: { [weak self] in self?.value(name) ?? "" },
                set: { [weak self] in self?.setField(name, to: $0) })
    }

    private func value(_ name: String) -> String {
        guard let card else { return "" }
        switch name {
        case "credit": return card.article.credit
        case "publication": return card.article.publicationName
        default: return card.article.value(of: name)
        }
    }

    private func setField(_ name: String, to value: String) {
        guard var next = card, self.value(name) != value else { return }
        switch name {
        case "credit": next.article.credit = value
        case "publication": next.article.publicationName = value
        default: next.article.set(name, to: value)
        }
        next.article.aiFilled.remove(name)              // edited by hand: no longer an AI answer
        // Typing in one field is one undo step, not one per letter.
        let continuing = lastEdit.map { $0.field == name && Date().timeIntervalSince($0.at) < 2 } ?? false
        apply(next, options, undoName: "Edit \(name.capitalized)", registerUndo: !continuing)
        lastEdit = (name, Date())
    }

    func isAIFilled(_ name: String) -> Bool { card?.article.aiFilled.contains(name) ?? false }

    @Published var showGuides = true
    @Published var inspector: InspectorTab = .content

    func applyStyle(_ style: CardOptions) {
        var next = options
        next.theme = style.theme
        next.logoShadow = style.logoShadow
        next.treatment = style.treatment
        if style.editorial { next.standardInks = style.standardInks }
        else { next.colors = style.colors }
        next.sizes = style.sizes
        next.fonts = style.fonts
        next.editorial = style.editorial
        next.standardStyle = style.standardStyle
        apply(card, next, undoName: "Apply Style")
    }

    func setStandardInks(_ inks: [String: StandardStyle.Ink]?) {
        option(\.standardInks, "Change Text Shades").wrappedValue = inks
    }

    func setColors(_ colors: [String: UInt32]?) {
        option(\.colors, "Change Colors").wrappedValue = colors
    }

    var logoShadow: Binding<Bool> { option(\.logoShadow, options.logoShadow ? "Remove Drop Shadow from Logo" : "Add Drop Shadow to Logo") }
    var theme: Binding<CardTheme> { option(\.theme, "Change Theme") }
    var showSubhead: Binding<Bool> { option(\.showSubhead, "Change Subhead") }
    var showImage: Binding<Bool> { option(\.showImage, "Change Article Image") }
    var showCredit: Binding<Bool> { option(\.showCredit, "Change Photo Credit") }
    func alignment(_ element: CardElement) -> Binding<CardAlignment> {
        Binding(get: { [weak self] in (self?.options ?? CardOptions()).alignment(of: element) },
                set: { [weak self] new in
                    guard let self, self.options.alignment(of: element) != new else { return }
                    var next = self.options
                    next.alignments[element] = new
                    self.apply(self.card, next, undoName: "Align \(element.label)")
                })
    }
    var treatment: Binding<CardTreatment> { option(\.treatment, "Change Treatment") }
    var cardShape: Binding<CardShape> { option(\.cardShape, "Change Card Shape") }
    var photoShape: Binding<PhotoShape> { option(\.photoShape, "Change Photo Shape") }

    // MARK: Fonts and sizes, one per text element

    var standardStyle: Binding<StandardStyle> { option(\.standardStyle, "Change Standard Style") }

    func resetDesignOverrides() {
        var next = options
        next.sizes = [:]
        next.standardInks = nil
        apply(card, next, undoName: "Reset Sizes and Colors")
    }

    var editorial: Binding<Bool> { option(\.editorial, "Change Typography") }

    // These are personal overrides. Keep the shared logo library and its detected fonts intact.
    private var typographyDomain = ""
    private var typographyKey: String { "typography." + typographyDomain }
    var savedTypography: CardOptions? {
        guard Domain.isValid(typographyDomain), let data = UserDefaults.standard.data(forKey: typographyKey) else { return nil }
        return try? JSONDecoder().decode(CardOptions.self, from: data)
    }

    func saveTypography() {
        guard Domain.isValid(typographyDomain) else { return }
        var preferences = CardOptions()
        preferences.editorial = options.editorial
        preferences.standardStyle = options.standardStyle
        preferences.fonts = options.fonts
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        UserDefaults.standard.set(data, forKey: typographyKey)
        status = "Saved typography for \(typographyDomain)."
        objectWillChange.send()
    }

    func resetTypography() {
        UserDefaults.standard.removeObject(forKey: typographyKey)
        var next = options
        next.editorial = false
        next.fonts = [:]
        apply(card, next, undoName: "Reset Card Fonts")
        status = "Using automatic fonts for \(typographyDomain)."
    }

    /// Font families installed on this Mac, for the font menus.
    static let fontFamilies: [String] = NSFontManager.shared.availableFontFamilies
        .filter { !$0.hasPrefix(".") && CardRenderer.cssName($0) == $0 }
        .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

    /// The font picked for an element; "" means the publication's own font.
    func font(_ element: CardElement) -> Binding<String> {
        Binding(get: { [weak self] in self?.options.fonts[element] ?? "" },
                set: { [weak self] new in
                    guard let self, (self.options.fonts[element] ?? "") != new else { return }
                    var next = self.options
                    next.fonts[element] = new.isEmpty ? nil : new
                    self.apply(self.card, next, undoName: "Change \(element.label) Font")
                })
    }

    /// The font an element uses when none is picked.
    func automaticFont(_ element: CardElement) -> String {
        guard let card else { return "" }
        switch element {
        case .headline: return card.headlineFont.family
        case .meta: return card.bylineFont?.family ?? card.dateFont?.family ?? card.bodyFont.family
        case .credit: return card.creditFont?.family ?? card.bodyFont.family
        default: return card.bodyFont.family
        }
    }

    /// The size an element is drawn at: the one picked, else the one the card chose.
    func size(_ element: CardElement) -> Binding<Double> {
        Binding(get: { [weak self] in
                    let range = element.sizeRange
                    let value = self?.options.sizes[element] ?? self?.elementSizes[element] ?? range.lowerBound
                    return min(max(value, range.lowerBound), range.upperBound)
                },
                set: { [weak self] new in
                    guard let self else { return }
                    let rounded = new.rounded()
                    guard self.options.sizes[element] != rounded else { return }
                    var next = self.options
                    next.sizes[element] = rounded
                    // Sliding is one undo step, not one per pixel.
                    let key = "size-\(element.rawValue)"
                    let continuing = self.lastEdit.map { $0.field == key && Date().timeIntervalSince($0.at) < 2 } ?? false
                    self.apply(self.card, next, undoName: "Change \(element.label) Size", registerUndo: !continuing, liveSize: true)
                    self.lastEdit = (key, Date())
                })
    }

    func hasPickedSize(_ element: CardElement) -> Bool { options.sizes[element] != nil }

    func useAutomaticSize(_ element: CardElement) {
        guard options.sizes[element] != nil else { return }
        var next = options
        next.sizes[element] = nil
        lastEdit = nil
        apply(card, next, undoName: "Reset \(element.label) Size")
    }

    // MARK: Moving elements by dragging in the preview

    private var moveStart: (options: CardOptions, offset: CardOffset)?

    /// Called as an element is dragged: `by` is the whole drag so far, in template pixels.
    func move(_ element: CardElement, by delta: CGSize) {
        if moveStart == nil { moveStart = (options, options.offsets[element] ?? CardOffset()) }
        guard let start = moveStart else { return }
        let limit = Double(max(canvasSize.width, canvasSize.height))
        let x = min(max(start.offset.x + delta.width, -limit), limit)
        let y = min(max(start.offset.y + delta.height, -limit), limit)
        options.offsets[element] = CardOffset(x: x.rounded(), y: y.rounded())
        renderLive()
    }

    /// The drag ended: the whole move becomes one undo step.
    func finishMove(_ element: CardElement) {
        guard let start = moveStart else { return }
        moveStart = nil
        let moved = options
        guard moved != start.options else { scheduleRender(); return }
        options = start.options
        lastEdit = nil
        apply(card, moved, undoName: "Move \(element.label)")
    }

    /// The part picked by clicking it in the preview. Arrow keys move it.
    @Published private(set) var selectedElement: CardElement?

    func select(_ element: CardElement?) {
        if let element {
            switch element {
            case .image: inspector = .layout
            case .logo: inspector = .design
            default: if inspector != .layout { inspector = .design }
            }
        }
        selectedElement = element
        // Take the keyboard away from any text field, so the arrow keys reach the card.
        if element != nil { NSApp.keyWindow?.makeFirstResponder(nil) }
    }

    /// Moves the selected part by a step, in template pixels. Returns false when nothing is selected.
    @discardableResult
    func nudgeSelected(dx: Double, dy: Double) -> Bool {
        guard let element = selectedElement, card != nil, elementRects[element] != nil else { return false }
        var next = options
        let old = next.offsets[element] ?? CardOffset()
        next.offsets[element] = CardOffset(x: old.x + dx, y: old.y + dy)
        // A run of key presses is one undo step.
        let key = "nudge-\(element.rawValue)"
        let continuing = lastEdit.map { $0.field == key && Date().timeIntervalSince($0.at) < 2 } ?? false
        apply(card, next, undoName: "Move \(element.label)", registerUndo: !continuing)
        lastEdit = (key, Date())
        return true
    }

    var hasMovedElements: Bool { options.offsets.values.contains { !$0.isZero } }

    func resetPositions() {
        guard hasMovedElements else { return }
        var next = options
        next.offsets = [:]
        apply(card, next, undoName: "Reset Positions")
    }

    private func option<T: Equatable>(_ path: WritableKeyPath<CardOptions, T>, _ name: String) -> Binding<T> {
        Binding(get: { [weak self] in self?.options[keyPath: path] ?? CardOptions()[keyPath: path] },
                set: { [weak self] new in
                    guard let self, self.options[keyPath: path] != new else { return }
                    var next = self.options
                    next[keyPath: path] = new
                    self.apply(self.card, next, undoName: name)
                })
    }

    private func apply(_ newCard: PreparedCard?, _ newOptions: CardOptions, undoName: String, registerUndo: Bool = true, liveSize: Bool = false) {
        let oldCard = card, oldOptions = options
        if registerUndo, let undoManager {
            undoManager.registerUndo(withTarget: self) { model in
                model.lastEdit = nil
                model.apply(oldCard, oldOptions, undoName: undoName)
            }
            undoManager.setActionName(undoName)
        }
        card = newCard
        options = newOptions
        if liveSize {
            renderLive(fileDeadline: .now + .milliseconds(300))
        } else {
            scheduleRender()
        }
    }

    // MARK: - Preview

    private func scheduleRender(immediately: Bool = false) {
        previewFile = nil
        renderTask?.cancel()
        liveRendering = false
        renderTask = Task {
            if !immediately { try? await Task.sleep(nanoseconds: 120_000_000) }
            guard !Task.isCancelled else { return }
            await renderOnce(.both)
        }
    }

    private var liveRendering = false
    private var livePending = false
    private var fileDeadline: ContinuousClock.Instant?

    /// For dragging: redraws straight away, and again as soon as that finishes if more
    /// changes arrived meanwhile, so the preview follows the pointer without a queue building up.
    private func renderLive(fileDeadline: ContinuousClock.Instant? = nil) {
        previewFile = nil
        self.fileDeadline = fileDeadline
        if liveRendering { livePending = true; return }
        liveRendering = true
        renderTask?.cancel()
        renderTask = Task {
            repeat {
                livePending = false
                await renderOnce(.preview)
                guard !Task.isCancelled else { return }
            } while livePending
            liveRendering = false
            // A new edit cancels this wait. Measure from the last slider change,
            // even if it arrived while an earlier frame was still rendering.
            guard let deadline = self.fileDeadline else { return }
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            guard !Task.isCancelled else { return }
            await renderOnce(.file)
        }
    }

    private enum RenderPass { case preview, file, both }

    private func renderOnce(_ pass: RenderPass) async {
        guard let card else { return }
        let id = cardID
        let options = self.options
        let (content, warnings) = card.content(options)
        do {
            if pass != .file {
                let frame = try await pipeline.renderer.preview(content, options: options)
                guard !Task.isCancelled, id == cardID, hasCard else { return }
                display(frame, warnings: warnings)
            }
            guard pass != .preview else { return }
            let full = try await pipeline.renderer.render(content, options: options)
            guard !Task.isCancelled, id == cardID, hasCard else { return }
            preview = NSImage(cgImage: full.image, size: full.canvas)
            let name = CardPipeline.fileName(for: card.article, options: options) + ".png"
            let file = await dragFiles.write(full.png, name: name)
            guard !Task.isCancelled, id == cardID, hasCard else { return }
            previewFile = file
        } catch {
            guard !Task.isCancelled, id == cardID, hasCard else { return }
            status = error.localizedDescription
        }
    }

    private func display(_ output: CardRenderer.Frame, warnings: [String]) {
        preview = NSImage(cgImage: output.image, size: output.canvas)
        elementRects = output.rects
        if let selectedElement, output.rects[selectedElement] == nil { self.selectedElement = nil }
        cardRect = output.cardRect
        elementSizes = output.sizes
        canvasSize = output.canvas
        logoMessages = warnings
        headlineMessage = output.headlineTruncated ? "Too long to fit, so it has been cut short." : ""
        subheadMessage = output.droppedSubhead ? "Left out: there was not enough room on the card." : ""
    }

    // Serialize writes so older edits cannot overwrite newer files.
    private let dragFiles = DragFiles()
    private actor DragFiles {
        func write(_ png: Data, name: String) -> URL? {
            guard !Task.isCancelled else { return nil }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ArticleCard Drag", isDirectory: true)
            let file = folder.appendingPathComponent(name)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try png.write(to: file, options: .atomic)
                return file
            } catch { return nil }
        }
    }

    // MARK: - Export

    func exportPNG() { export(psd: AppSettings.exportBoth, png: true) }
    func exportPSD() { export(psd: true, png: AppSettings.exportBoth) }

    private func export(psd: Bool, png: Bool) {
        guard canExport, let card else { return }
        let options = self.options
        let base = CardPipeline.fileName(for: card.article, options: options)

        // The sandbox only lets the app write where the person points, so ask each time.
        var pngURL: URL?, psdURL: URL?
        if psd && png {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "Export"
            panel.message = "Choose a folder for \(base).png and \(base).psd"
            guard panel.runModal() == .OK, let folder = panel.url else { return }
            pngURL = folder.appendingPathComponent(base + ".png")
            psdURL = folder.appendingPathComponent(base + ".psd")
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = base + (psd ? ".psd" : ".png")
            panel.allowedContentTypes = [psd ? (UTType(filenameExtension: "psd") ?? .data) : .png]
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            if psd { psdURL = url } else { pngURL = url }
        }

        isExporting = true
        status = "Exporting…"
        Task {
            defer { isExporting = false }
            do {
                if let pngURL {
                    let (output, _) = try await pipeline.render(card, options: options)
                    try PNGExporter.write(output, to: pngURL)
                }
                if let psdURL {
                    try await pipeline.psd(card, options: options).write(to: psdURL, options: .atomic)
                }
                status = "Exported " + [pngURL, psdURL].compactMap { $0?.lastPathComponent }.joined(separator: " and ")
            } catch {
                status = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Per-card logo

    @Published private(set) var choosingLogo = false
    @Published private(set) var customLogoError = ""

    var useCustomLogo: Binding<Bool> {
        Binding(get: { self.card?.useCustomLogo == true }, set: { enabled in
            guard var next = self.card, next.customLogo != nil, next.useCustomLogo != enabled else { return }
            next.useCustomLogo = enabled
            self.customLogoError = ""
            self.apply(next, self.options, undoName: enabled ? "Use Custom Logo" : "Restore Original Logo")
        })
    }

    func chooseCardLogo() {
        guard hasCard, !choosingLogo else { return }
        let id = cardID
        let panel = NSOpenPanel()
        panel.title = "Choose Logo for This Card"
        panel.prompt = "Choose Logo"
        panel.allowedContentTypes = [.png, .svg, .jpeg, .webP, .gif]
        panel.message = "PNG, SVG, JPEG, WebP or GIF up to 3 MB. The publication library stays unchanged."
        guard panel.runModal() == .OK, let url = panel.url, id == cardID else { return }
        customLogoError = ""
        choosingLogo = true
        Task {
            defer { choosingLogo = false }
            do {
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                let data = try file.read(upToCount: LogoResolver.maxDownloadBytes + 1) ?? Data()
                guard data.count <= LogoResolver.maxDownloadBytes else {
                    customLogoError = "Choose a logo of 3 MB or less."
                    return
                }
                let logo = await LogoResolver.prepare(data, sourceURL: "", label: url.lastPathComponent)
                guard id == cardID, var next = card else { return }
                guard let logo else {
                    customLogoError = "Couldn’t use this image. Try a PNG, SVG, JPEG, WebP or GIF at least 16 × 8 pixels."
                    return
                }
                next.customLogo = logo
                next.useCustomLogo = true
                lastEdit = nil
                apply(next, options, undoName: "Choose Logo")
            } catch {
                customLogoError = "Couldn’t read the logo. \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Library

    func refreshLibrary() { publications = library.publications }

    /// Command-S: save the freshly pulled logo and matched fonts for this publication.
    func saveToLibrary() {
        guard var next = card, canSaveToLibrary else { return }
        let before = card
        let previous = snapshot(of: next.article.domain)
        do {
            let entry = try pipeline.saveToLibrary(&next)
            card = next
            refreshLibrary()
            selection = entry.domain
            libraryMessage = ""
            status = "Saved \(entry.name) to the library."
            undoManager?.registerUndo(withTarget: self) { model in
                model.restore(previous, domain: entry.domain)
                if model.card?.article.domain == entry.domain { model.card = before }
                model.status = ""
            }
            undoManager?.setActionName("Save to Library")
        } catch {
            libraryMessage = error.localizedDescription
        }
    }

    func rename(_ publication: Publication, to name: String) {
        let old = publication.name
        guard (try? library.rename(domain: publication.domain, to: name)) != nil else { return }
        refreshLibrary()
        undoManager?.registerUndo(withTarget: self) { model in
            if let current = model.library.publication(for: publication.domain) { model.rename(current, to: old) }
        }
        undoManager?.setActionName("Rename Publication")
    }

    func confirmRemoval() {
        guard let publication = removalCandidate else { return }
        removalCandidate = nil
        let previous = snapshot(of: publication.domain)
        guard (try? library.remove(domain: publication.domain)) != nil else { return }
        if selection == publication.domain { selection = nil }
        refreshLibrary()
        undoManager?.registerUndo(withTarget: self) { model in model.restore(previous, domain: publication.domain) }
        undoManager?.setActionName("Remove Publication")
    }

    /// Replaces a publication's logo with an image file (dropped on its row, or chosen).
    func replaceLogo(domain: String, name: String = "", with data: Data) {
        let previous = snapshot(of: domain)
        Task {
            do {
                let entry = try await library.saveLogo(domain: domain, name: name, imageData: data)
                refreshLibrary()
                selection = entry.domain
                libraryMessage = ""
                reloadSavedLogo(for: entry.domain)
                undoManager?.registerUndo(withTarget: self) { model in
                    model.restore(previous, domain: entry.domain)
                    model.reloadSavedLogo(for: entry.domain)
                }
                undoManager?.setActionName("Replace Logo")
            } catch {
                libraryMessage = error.localizedDescription
            }
        }
    }

    func addPublication(domain: String, name: String, logo: Data) {
        replaceLogo(domain: domain, name: name, with: logo)
    }

    /// Pull fresh logo candidates from the page, ignoring the saved one.
    func repullLogo() {
        guard let card, card.article.url != nil else { return }
        Task {
            if let logo = await LogoResolver.resolve(card.article.logoCandidates, referer: card.article.url) {
                guard var next = self.card else { return }
                next.apply(logo)
                apply(next, options, undoName: "Pull Logo Again")
            } else {
                libraryMessage = "No logo could be pulled from the page."
            }
        }
    }

    func exportLibrary() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Article Card Library.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try library.exportData().write(to: url, options: .atomic); status = "Library exported." }
        catch { status = "Export failed: \(error.localizedDescription)" }
    }

    func importLibrary() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let count = try library.importData(Data(contentsOf: url))
            refreshLibrary()
            status = "Imported \(count) publication\(count == 1 ? "" : "s")."
        } catch {
            status = error.localizedDescription
        }
    }

    private typealias Saved = (entry: Publication, logo: Data?, logoDark: Data?)

    private func snapshot(of domain: String) -> Saved? {
        guard let entry = library.publication(for: domain) else { return nil }
        return (entry, library.logoData(entry, dark: false), library.logoData(entry, dark: true))
    }

    private func restore(_ saved: Saved?, domain: String) {
        try? library.remove(domain: domain)
        if let saved { try? library.restore(saved.entry, logo: saved.logo, logoDark: saved.logoDark) }
        refreshLibrary()
    }

    /// After the library changes, show the saved logo on the open card for that publication.
    private func reloadSavedLogo(for domain: String) {
        guard var next = card, next.article.domain == domain else { return }
        pipeline.useSavedLogo(&next)
        card = next
        scheduleRender()
    }
}

/// User settings. The API key is not here: it lives in the Keychain.
enum AppSettings {
    static let neverUseAIKey = "neverUseAI"
    static let exportBothKey = "exportBoth"

    static var neverUseAI: Bool {
        UserDefaults.standard.object(forKey: neverUseAIKey) as? Bool ?? true        // AI is off unless switched on
    }
    static var exportBoth: Bool { UserDefaults.standard.bool(forKey: exportBothKey) }
}
