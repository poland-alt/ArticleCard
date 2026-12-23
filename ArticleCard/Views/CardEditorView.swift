import SwiftUI
import UniformTypeIdentifiers
import ArticleCardCore

/// The link field, the live preview, the options beside it, and the buttons at the bottom right.
struct CardEditorView: View {
    @EnvironmentObject private var model: AppModel
    @FocusState private var linkFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if model.hasCard {
                linkBar
                Divider()
                HStack(spacing: 0) {
                    CardPreviewView()
                    Divider()
                    OptionsPanel().frame(width: 340).id(model.cardID)
                }
                Divider()
                bottomBar
            } else {
                welcome
            }
        }
        .onAppear { linkFocused = true }
        .onChange(of: model.hasCard) { _, active in linkFocused = !active }
        .onChange(of: model.link) { old, new in model.linkEdited(from: old, to: new) }
    }

    private var welcome: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: "newspaper.fill")
                        .font(.system(size: 44)).foregroundStyle(Color.accentColor)
                    Text("Create an Article Card").font(.largeTitle.bold())
                    Text("Paste a link or drop it anywhere in this window.")
                        .foregroundStyle(.secondary)
                    VStack(spacing: 8) {
                        HStack {
                            Image(systemName: "link").foregroundStyle(.secondary)
                            TextField("Paste an article URL", text: $model.link)
                                .focused($linkFocused).textFieldStyle(.plain)
                                .onSubmit { model.load() }
                            if model.isLoading {
                                ProgressView().controlSize(.small)
                                Button("Cancel") { model.cancel() }.keyboardShortcut(.cancelAction)
                            } else if model.link.isEmpty {
                                Button("Paste from Clipboard") { model.pasteLink() }.buttonStyle(.borderedProminent)
                            } else {
                                Button("Load") { model.load() }.buttonStyle(.borderedProminent)
                            }
                        }
                        .padding(10)
                        .background(.background, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(linkFocused ? Color.accentColor : .secondary.opacity(0.4), lineWidth: 1.5))
                        if !model.linkMessage.isEmpty {
                            Text(model.linkMessage).foregroundStyle(.red).multilineTextAlignment(.center)
                        }
                        if !model.status.isEmpty { Text(model.status).foregroundStyle(.secondary) }
                    }
                    manualEntry.disabled(model.isLoading)
                }
                .frame(maxWidth: 500).padding(30)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
        }
    }

    @ViewBuilder private var manualEntry: some View {
        if model.publications.isEmpty {
            Button("Enter Manually") { model.startManual() }.buttonStyle(.link)
        } else {
            Menu("Enter Manually") {
                if let url = CardPipeline.parseLink(model.link) {
                    Button("Use \(Domain.normalise(url))") { model.startManual() }
                }
                Button("Blank Card") {
                    model.link = ""
                    model.startManual()
                }
                Section("Saved Publications") {
                    ForEach(model.publications) { publication in
                        Button(publication.name) { model.startManual(domain: publication.domain) }
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .fixedSize()
        }
    }

    private var linkBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Article link", text: $model.link, prompt: Text("Paste an article link"))
                    .textFieldStyle(.roundedBorder)
                    .focused($linkFocused)
                    .onSubmit { model.load() }
                Button("Paste") { model.pasteLink() }
                    .help("Paste a link from the clipboard (Command-V)")
                Button("Load") { model.load() }
                    .disabled(model.link.isEmpty || model.isLoading)
            }
            // Problems are shown here, next to the field, rather than in an alert.
            if !model.linkMessage.isEmpty {
                HStack(spacing: 10) {
                    Label(model.linkMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.callout)
                    if model.offerManual {
                        manualEntry.controlSize(.small)
                    }
                }
            }
        }
        .padding(12)
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            if model.isLoading || model.isExporting {
                ProgressView().controlSize(.small)
            }
            Text(model.status)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button("Cancel", role: .cancel) { model.cancel() }
                .keyboardShortcut(.cancelAction)
                .disabled(!model.hasCard && !model.isLoading)
            Button("Export as PSD…") { model.exportPSD() }
                .disabled(!model.canExport)
            // The one default button: bottom right, accent colour, triggered by Return.
            Button("Export PNG") { model.exportPNG() }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canExport)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

/// Lets each part of the card be dragged to a new place, with guides that appear when it
/// lines up with the card or with another part. Sits exactly over the preview image.
private struct ElementDragLayer: View {
    @EnvironmentObject private var model: AppModel
    @State private var hovered: CardElement?
    @State private var drag: ActiveDrag?

    /// Everything fixed at the moment a drag starts, in template pixels.
    private struct ActiveDrag {
        var element: CardElement
        var startRect: CGRect
        var xTargets: [CGFloat]
        var yTargets: [CGFloat]
        var rect: CGRect
        var xGuides: [CGFloat] = []
        var yGuides: [CGFloat] = []
    }

    /// Smaller things first, so the credit under the photo can be picked on its own.
    private static let pickOrder: [CardElement] = [.credit, .logo, .subhead, .headline, .image, .meta]
    /// How close, in screen points, an edge must come to a guide before it snaps.
    private static let snapDistance: CGFloat = 6
    private static let guideColor = Color(red: 1, green: 0.2, blue: 0.55)

    var body: some View {
        GeometryReader { geo in
            let scale = geo.size.width / max(model.canvasSize.width, 1)
            ZStack(alignment: .topLeading) {
                Color.clear
                if let drag {
                    guides(drag, scale: scale, size: geo.size)
                    outline(drag.rect, scale: scale, dashed: false)
                } else {
                    if let selected = model.selectedElement, let rect = model.elementRects[selected] {
                        outline(rect, scale: scale, dashed: false)
                    }
                    if let hovered, hovered != model.selectedElement, let rect = model.elementRects[hovered] {
                        outline(rect, scale: scale, dashed: true)
                    }
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard drag == nil else { return }
                if case .active(let point) = phase { hovered = element(at: point, scale: scale) } else { hovered = nil }
            }
            .gesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { gesture in
                        if drag == nil {
                            drag = begin(at: gesture.startLocation, scale: scale)
                            model.select(drag?.element)
                        }
                        guard var active = drag else { return }
                        var delta = CGSize(width: gesture.translation.width / scale, height: gesture.translation.height / scale)
                        active.xGuides = []
                        active.yGuides = []
                        // Holding Command moves freely, without snapping.
                        if model.showGuides && !NSEvent.modifierFlags.contains(.command) {
                            let reach = Self.snapDistance / scale
                            let moved = active.startRect.offsetBy(dx: delta.width, dy: delta.height)
                            if let snap = Self.snap([moved.minX, moved.midX, moved.maxX], to: active.xTargets, within: reach) {
                                delta.width += snap.shift
                                active.xGuides = snap.lines
                            }
                            if let snap = Self.snap([moved.minY, moved.midY, moved.maxY], to: active.yTargets, within: reach) {
                                delta.height += snap.shift
                                active.yGuides = snap.lines
                            }
                        }
                        active.rect = active.startRect.offsetBy(dx: delta.width, dy: delta.height)
                        drag = active
                        model.move(active.element, by: delta)
                    }
                    .onEnded { _ in
                        if let drag { model.finishMove(drag.element) }
                        drag = nil
                    }
            )
            // A click picks a part (or, on empty space, nothing) for the arrow keys.
            .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                model.select(element(at: tap.location, scale: scale))
            })
            .help("Drag the logo, headline, subhead, photo, credit or byline to move it. Guides show when it lines up; hold Command to move freely. Click a part, then use the arrow keys to nudge it (Shift for bigger steps).")
        }
    }

    private func outline(_ rect: CGRect, scale: CGFloat, dashed: Bool) -> some View {
        RoundedRectangle(cornerRadius: 3)
            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 1.5, dash: dashed ? [5, 4] : []))
            .frame(width: rect.width * scale + 8, height: rect.height * scale + 8)
            .offset(x: rect.minX * scale - 4, y: rect.minY * scale - 4)
            .allowsHitTesting(false)
    }

    /// Guide lines run the full height or width of the card.
    private func guides(_ drag: ActiveDrag, scale: CGFloat, size: CGSize) -> some View {
        let card = model.cardRect.isEmpty ? CGRect(origin: .zero, size: model.canvasSize) : model.cardRect
        return ZStack(alignment: .topLeading) {
            ForEach(drag.xGuides, id: \.self) { x in
                Rectangle().fill(Self.guideColor)
                    .frame(width: 1, height: card.height * scale)
                    .offset(x: x * scale - 0.5, y: card.minY * scale)
            }
            ForEach(drag.yGuides, id: \.self) { y in
                Rectangle().fill(Self.guideColor)
                    .frame(width: card.width * scale, height: 1)
                    .offset(x: card.minX * scale, y: y * scale - 0.5)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    private func element(at point: CGPoint, scale: CGFloat) -> CardElement? {
        let spot = CGPoint(x: point.x / scale, y: point.y / scale)
        return Self.pickOrder.first { model.elementRects[$0]?.insetBy(dx: -6, dy: -6).contains(spot) ?? false }
    }

    /// Picks the element under the pointer and collects what it can line up with: the card's
    /// centre and edges, the other parts' edges and centres, and its own place in the template.
    private func begin(at point: CGPoint, scale: CGFloat) -> ActiveDrag? {
        guard let element = element(at: point, scale: scale), let rect = model.elementRects[element] else { return nil }
        var xs: [CGFloat] = [], ys: [CGFloat] = []
        let card = model.cardRect
        if !card.isEmpty {
            xs += [card.minX, card.midX, card.maxX]
            ys += [card.minY, card.midY, card.maxY]
        }
        for (other, r) in model.elementRects where other != element {
            xs += [r.minX, r.midX, r.maxX]
            ys += [r.minY, r.midY, r.maxY]
        }
        let offset = model.options.offsets[element] ?? CardOffset()
        let home = rect.offsetBy(dx: -offset.x, dy: -offset.y)
        xs += [home.minX, home.midX, home.maxX]
        ys += [home.minY, home.midY, home.maxY]
        hovered = nil
        return ActiveDrag(element: element, startRect: rect, xTargets: xs, yTargets: ys, rect: rect)
    }

    /// The smallest shift that puts one of `edges` on one of `targets`, and every target line
    /// the element then sits on.
    private static func snap(_ edges: [CGFloat], to targets: [CGFloat], within reach: CGFloat) -> (shift: CGFloat, lines: [CGFloat])? {
        var best: CGFloat?
        for edge in edges {
            for target in targets where abs(target - edge) <= reach && abs(target - edge) < abs(best ?? .infinity) {
                best = target - edge
            }
        }
        guard let shift = best else { return nil }
        var lines: [CGFloat] = []
        for target in targets where edges.contains(where: { abs($0 + shift - target) < 0.5 }) {
            if !lines.contains(where: { abs($0 - target) < 0.5 }) { lines.append(target) }
        }
        return (shift, lines)
    }
}

private enum Zoom: String, CaseIterable { case fit = "Fit", half = "50%", full = "100%" }
private enum Backdrop: String, CaseIterable { case grid = "Checkerboard", white = "White", black = "Black" }

struct CardPreviewView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.displayScale) private var displayScale
    @State private var zoom = Zoom.fit
    @State private var backdrop = Backdrop.grid

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                ZStack {
                    Color(nsColor: .underPageBackgroundColor)
                    if let image = model.preview {
                        let width = model.canvasSize.width * CGFloat(CardRenderer.exportScale)
                        let height = model.canvasSize.height * CGFloat(CardRenderer.exportScale)
                        let fit = max(0.01, min((geo.size.width - 40) / width, (geo.size.height - 40) / height))
                        let scale = zoom == .fit ? fit : (zoom == .half ? 0.5 : 1) / displayScale
                        ScrollView([.horizontal, .vertical]) {
                            Image(nsImage: image).resizable().interpolation(.high)
                                .frame(width: width * scale, height: height * scale)
                                .background {
                                    switch backdrop {
                                    case .grid: Checkerboard()
                                    case .white: Color.white
                                    case .black: Color.black
                                    }
                                }
                                .overlay { ElementDragLayer() }
                                .padding(20)
                                .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                        }
                        .defaultScrollAnchor(.center)
                        .opacity(model.isLoading ? 0.4 : 1)
                    } else { ProgressView() }
                }
            }
            Divider()
            HStack(spacing: 12) {
                Picker("Zoom", selection: $zoom) {
                    ForEach(Zoom.allCases, id: \.self) { Text($0.rawValue) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Picker("Preview background", selection: $backdrop) {
                    ForEach(Backdrop.allCases, id: \.self) { item in
                        Image(systemName: item == .grid ? "checkerboard.rectangle" : (item == .white ? "sun.max" : "moon.fill"))
                            .accessibilityLabel(item.rawValue).help(item.rawValue)
                    }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer(minLength: 0)
                if let image = model.preview {
                    let width = Int(model.canvasSize.width) * CardRenderer.exportScale
                    let height = Int(model.canvasSize.height) * CardRenderer.exportScale
                    Text(verbatim: "\(width) × \(height) px")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .help("Export dimensions")
                    dragOutHandle(image).disabled(!model.canExport || model.previewFile == nil)
                }
            }.padding(.horizontal, 12).padding(.vertical, 9)
        }
        .onChange(of: model.cardID) { _, _ in zoom = .fit }
    }
}

private struct Checkerboard: View {
    var body: some View {
        Canvas { context, size in
            let cell: CGFloat = 10
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.78)))
            var row = 0
            var y: CGFloat = 0
            while y < size.height {
                var x: CGFloat = row % 2 == 0 ? 0 : cell
                while x < size.width {
                    context.fill(Path(CGRect(x: x, y: y, width: cell, height: cell)), with: .color(Color(white: 0.66)))
                    x += cell * 2
                }
                y += cell
                row += 1
            }
        }
    }
}

/// Drag the rendered PNG without covering the artwork.
extension CardPreviewView {
    /// Dragging inside the card moves its parts, so dragging the finished card out to the
    /// video editor starts from this handle instead.
    func dragOutHandle(_ image: NSImage) -> some View {
        Label("Drag Card Out", systemImage: "arrow.up.forward.app")
            .font(.caption)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.separator))
            .onDrag {
                guard let file = model.previewFile, let provider = NSItemProvider(contentsOf: file) else { return NSItemProvider() }
                provider.suggestedName = file.deletingPathExtension().lastPathComponent
                return provider
            } preview: {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).frame(width: 240)
            }
            .help("Drag from here into your video editor, or press Return to export the card.")
    }
}

enum InspectorTab: String, CaseIterable { case content = "Content", design = "Design", layout = "Layout" }

struct OptionsPanel: View {
    @State private var showingFontDiagnostics = false
    @FocusState private var focusedField: String?

    @EnvironmentObject private var model: AppModel

    private var card: PreparedCard? { model.card }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Inspector", selection: $model.inspector) {
                ForEach(InspectorTab.allCases, id: \.self) { Text($0.rawValue) }
            }.pickerStyle(.segmented).labelsHidden().padding(12)
            Divider()
            Form {
                switch model.inspector {
                case .content: contentFields
                case .design: design
                case .layout: layout
                }
            }.formStyle(.grouped).id(model.inspector)
        }
        .task(id: model.cardID) {
            // Let the split view finish changing columns before assigning keyboard focus.
            guard model.isManual else { return }
            await Task.yield()
            if !Task.isCancelled && focusedField == nil { focusedField = "headline" }
        }
    }

    @ViewBuilder private var contentFields: some View {
        Section("Text") {
            field("Headline", "headline", lines: 2...4, message: model.headlineMessage)
            if card?.article.subhead.isEmpty == false {
                Toggle("Show subhead", isOn: model.showSubhead)
            }
            field("Subhead", "subhead", lines: 2...5, message: model.showSubhead.wrappedValue ? model.subheadMessage : "")
            field("Byline", "byline", lines: 1...2)
            field("Date", "date", lines: 1...1)
            field("Publication", "publication", lines: 1...1)
        }
        Section("Logo") {
            HStack {
                if let logo = card?.customLogo {
                    LogoThumbnail(data: logo.png)
                    Text(logo.sourceLabel).lineLimit(1).truncationMode(.middle).help(logo.sourceLabel)
                } else {
                    Text(logoSummary).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.choosingLogo { ProgressView().controlSize(.small) }
                Button(card?.customLogo == nil ? "Choose Logo…" : "Replace…") { model.chooseCardLogo() }
                    .disabled(model.choosingLogo || model.isLoading)
            }
            if card?.customLogo != nil {
                Toggle("Use custom logo on this card", isOn: model.useCustomLogo)
                Text(card?.useCustomLogo == true ? "The saved publication logo stays unchanged." : "Using the original logo or publication name.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            note(model.customLogoError)
        }
        if card?.image != nil {
            Section("Photo") {
                Toggle("Article image", isOn: model.showImage)
                if model.showImage.wrappedValue {
                    Toggle("Photo credit", isOn: model.showCredit)
                }
            }
        } else if !model.isManual {
            note(card?.imageNote ?? "", isProblem: false)
        }
        if model.showImage.wrappedValue && model.showCredit.wrappedValue {
            Section {
                field("Photo credit", "credit", lines: 1...2,
                      message: (card?.article.credit.isEmpty ?? true) ? "No credit was found. Type one, or leave it empty." : "", isProblem: false)
            }
        }
    }

    @ViewBuilder private var design: some View {
        Section("Appearance") {
            Picker("Theme", selection: model.theme) {
                Text("Light").tag(CardTheme.light)
                Text("Dark").tag(CardTheme.dark)
            }
            .pickerStyle(.segmented)

            if model.elementRects[.logo] != nil {
                Toggle("Add Drop Shadow to Logo", isOn: model.logoShadow)
                    .help("Add a shadow that follows the logo or publication lettering.")
            }
            StyleControls()
        }
        Section("Typography") {
            Picker("Typography", selection: model.editorial) {
                Text("Match Publication").tag(false)
                Text("Standard Style").tag(true)
            }.labelsHidden().pickerStyle(.segmented)
            if model.options.editorial { StandardStylePicker() }
            if let domain = card?.article.domain, Domain.isValid(domain) {
                let saved = model.savedTypography
                let unchanged = saved?.editorial == model.options.editorial && saved?.fonts == model.options.fonts
                    && (!model.options.editorial || saved?.standardStyle == model.options.standardStyle)
                if model.options.editorial || !model.options.fonts.isEmpty || saved != nil {
                    Text(domain).font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button(unchanged ? "Fonts Saved" : "Save Fonts for Site") { model.saveTypography() }
                            .disabled(unchanged || (!model.options.editorial && model.options.fonts.isEmpty))
                        if saved != nil { Button("Reset") { model.resetTypography() } }
                    }
                }
            }
        }
        if !resizableElements.isEmpty {
            Section("Fonts and Sizes") {
                ForEach(resizableElements, id: \.self) { element in
                    sizeControls(element).listRowBackground(element == model.selectedElement ? Color.accentColor.opacity(0.12) : Color.clear)
                }
            }
        }

        Section("Publication") {
            LabeledContent("Original logo") {
                VStack(alignment: .trailing, spacing: 4) {
                    Text(logoSummary).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                    if card?.publication != nil, card?.freshLogo == nil, card?.article.url != nil {
                        Button("Pull Again from Page") { model.repullLogo() }.controlSize(.small)
                    }
                }
            }
            ForEach(model.logoMessages, id: \.self) { note($0, isProblem: false) }
            LabeledContent("Matched headline") { Text(card?.headlineFont.summary ?? "").foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
            LabeledContent("Matched text") { Text(card?.bodyFont.summary ?? "").foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
            if let card {
                Button("Font Diagnostics…") { showingFontDiagnostics = true }
                    .sheet(isPresented: $showingFontDiagnostics) {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Font Diagnostics").font(.title2.bold())
                            Text("Automatic matches for this load, before Standard Style or manual overrides.")
                                .foregroundStyle(.secondary)
                            Divider()
                            ScrollView {
                                Text(card.fontDiagnostics)
                                    .font(.system(.body, design: .monospaced))
                                    .lineSpacing(3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                            Divider()
                            HStack {
                                Button("Copy Report") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(card.fontDiagnostics, forType: .string)
                                }
                                Spacer()
                                Button("Done") { showingFontDiagnostics = false }
                                    .keyboardShortcut(.defaultAction)
                            }
                        }
                        .padding(22)
                        .frame(width: 570, height: 460)
                    }
            }
            if model.canSaveToLibrary, let domain = card?.article.domain {
                HStack {
                    Text(card?.freshLogo != nil ? "Save the original logo and fonts for \(domain)?" : "Save these fonts for \(domain)?")
                        .font(.callout)
                    Spacer()
                    Button("Save") { model.saveToLibrary() }
                        .help("Save to the library (Command-S)")
                }
            }
        }
    }

    @ViewBuilder private var layout: some View {
        Section("Format") {
            Picker("Card shape", selection: model.cardShape) {
                ForEach(CardShape.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            if model.options.showImage && card?.image != nil {
                Picker("Photo shape", selection: model.photoShape) {
                    ForEach(PhotoShape.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            HStack {
                Text("Paper")
                Spacer(minLength: 6)
                Picker("Paper", selection: model.treatment) {
                    ForEach(CardTreatment.allCases, id: \.self) { style in
                        Text(style.shortLabel).accessibilityLabel(style.label).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            .help("Torn Newsprint, Ruled Notebook, or Photocopy")
        }
        if !visibleElements.isEmpty {
            Section("Alignment") {
                ForEach(visibleElements, id: \.self) { element in
                    Picker(element.label, selection: model.alignment(element)) {
                        Image(systemName: "text.alignleft").accessibilityLabel("Left").tag(CardAlignment.left)
                        Image(systemName: "text.aligncenter").accessibilityLabel("Center").tag(CardAlignment.center)
                        Image(systemName: "text.alignright").accessibilityLabel("Right").tag(CardAlignment.right)
                    }
                    .pickerStyle(.segmented)
                }
            }
        }

        Section("Position") {
            Toggle("Snap to guides", isOn: $model.showGuides)
            if let element = model.selectedElement {
                let offset = model.options.offsets[element] ?? CardOffset()
                LabeledContent(element.label, value: "X \(Int(offset.x))   Y \(Int(offset.y))")
            }
            Text("Drag a part or use the arrow keys to move it. Hold Shift for 10 px steps.").font(.caption).foregroundStyle(.secondary)
        }
        if model.hasMovedElements {
            Section {
                HStack {
                    Text("Some parts have been moved.").font(.callout)
                    Spacer()
                    Button("Reset Positions") { model.resetPositions() }
                }
            }
        }
    }

    private var logoSummary: String {
        guard let card else { return "" }
        if let fresh = card.freshLogo { return "Pulled from the \(fresh.sourceLabel). Not saved yet." }
        if card.logoForLight != nil || card.logoForDark != nil { return "Saved logo for \(card.article.domain)" }
        return "None"
    }

    @ViewBuilder
    private func field(_ label: String, _ name: String, lines: ClosedRange<Int>, message: String = "", isProblem: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            TextField(label, text: model.field(name), axis: .vertical)
                .focused($focusedField, equals: name)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .lineLimit(lines)
            if model.isAIFilled(name) {
                Label("Filled in by AI. Check it before exporting.", systemImage: "sparkles")
                    .font(.caption).foregroundStyle(.orange)
            }
            note(message, isProblem: isProblem)
        }
    }

    @ViewBuilder
    private func sizeControls(_ element: CardElement) -> some View {
        let size = model.size(element)
        VStack(alignment: .leading, spacing: 6) {
            if element == .logo {
                Text("Logo")
            } else if let design = model.options.standardDesign {
                let face = element == .headline ? design.headline
                    : (element == .subhead ? design.subheadFace ?? design.body : design.body)
                LabeledContent(element.label, value: face.family + (face.italic ? " Italic" : ""))
            } else {
                Picker(element.label, selection: model.font(element)) {
                    Text("Automatic (\(model.automaticFont(element)))").tag("")
                    Divider()
                    ForEach(AppModel.fontFamilies, id: \.self) { Text($0).tag($0) }
                }
                if let face = element == .headline ? card?.headlineFont : card?.bodyFont,
                   element == .headline || element == .subhead {
                    if let family = model.options.fonts[element] {
                        let actual = FontResolver.closestWeight(family, to: face.weight, italic: face.italic)
                        if actual != face.weight {
                            note("This family lacks a genuine \(face.weight)\(face.italic ? " italic" : " upright") face.")
                        }
                    } else {
                        Text(face.faceLabel).font(.caption).foregroundStyle(.secondary)
                        if let f = card?.article.fonts {
                            let requested = element == .headline ? f.headlineWeight : f.bodyWeight
                            if face.weight != requested && !model.isManual {
                                note("Weight \(requested) unavailable. Using \(face.weight).", isProblem: false)
                            }
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                Slider(value: size, in: element.sizeRange)
                    .accessibilityLabel("\(element.label) size")
                Text("\(Int(size.wrappedValue.rounded()))" + (element == .logo ? "%" : ""))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: element == .logo ? 44 : 30, alignment: .trailing)
                Button("Auto") { model.useAutomaticSize(element) }
                    .controlSize(.small)
                    .disabled(!model.hasPickedSize(element))
                    .help("Back to the size the card picks")
            }
        }
    }

    private var resizableElements: [CardElement] {
        var elements = visibleElements.filter { $0 == .logo || CardElement.text.contains($0) }
        if let selected = model.selectedElement, let index = elements.firstIndex(of: selected) {
            elements.insert(elements.remove(at: index), at: 0)
        }
        return elements
    }

    /// Only the parts that are on the card get controls.
    private var visibleElements: [CardElement] {
        CardElement.allCases.filter { model.elementRects[$0] != nil }
    }

    @ViewBuilder
    private func note(_ text: String, isProblem: Bool = true) -> some View {
        if !text.isEmpty {
            Label(text, systemImage: isProblem ? "exclamationmark.triangle" : "info.circle")
                .font(.caption)
                .foregroundStyle(isProblem ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
