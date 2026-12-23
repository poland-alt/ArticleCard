import SwiftUI
import ArticleCardCore

struct StyleControls: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("designStyles") private var data = Data()
    @State private var colorsExpanded = false
    @State private var naming = false
    @State private var name = ""

    private var styles: [String: CardOptions] {
        (try? JSONDecoder().decode([String: CardOptions].self, from: data)) ?? [:]
    }

    private func save(_ key: String, _ style: CardOptions?) {
        var values = styles
        values[key] = style
        if let encoded = try? JSONEncoder().encode(values) { data = encoded }
    }

    private func color(_ key: String, _ light: UInt32, _ dark: UInt32) -> Binding<Color> {
        Binding {
            let rgb = model.options.effectiveColors[key] ?? (model.options.theme == .light ? light : dark)
            return Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255,
                         blue: Double(rgb & 255) / 255)
        } set: { value in
            guard let c = NSColor(value).usingColorSpace(.sRGB) else { return }
            var colors = model.options.colors ?? [:]
            func byte(_ x: CGFloat) -> UInt32 { UInt32((min(1, max(0, x)) * 255).rounded()) }
            colors[key] = byte(c.redComponent) << 16 | byte(c.greenComponent) << 8 | byte(c.blueComponent)
            model.setColors(colors)
        }
    }

    private func shades(_ label: String, _ key: String) -> some View {
        LabeledContent(label) {
            HStack(spacing: 5) {
                ForEach(StandardStyle.Ink.allCases, id: \.self) { ink in
                    let rgb = ink.rgb(model.options.theme)
                    let selected = model.options.effectiveColors[key] == rgb
                    Button {
                        var inks = model.options.standardInks ?? [:]
                        inks[key] = ink
                        model.setStandardInks(inks)
                    } label: {
                        Circle()
                            .fill(Color(.sRGB, white: Double(rgb & 255) / 255, opacity: 1))
                            .overlay(Circle().strokeBorder(.secondary.opacity(0.4)))
                            .frame(width: 19, height: 19)
                            .padding(3)
                            .overlay(Circle().strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(label), \(ink.rawValue) contrast")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(String(format: "#%06X", rgb))
                }
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { colorsExpanded.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.caption.bold()).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(colorsExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                    Text("Colors")
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(colorsExpanded ? "Expanded" : "Collapsed")
            if colorsExpanded {
                VStack(spacing: 8) {
                    if model.options.editorial {
                        shades("Headline", "text")
                        shades("Subhead", "text-soft")
                        shades("Secondary text", "text-muted")
                        Button("Reset Colors") { model.setStandardInks(nil) }
                            .disabled(model.options.standardInks == nil)
                    } else {
                        ColorPicker("Card", selection: color("card-bg", 0xffffff, 0x131313), supportsOpacity: false)
                        ColorPicker("Headline", selection: color("text", 0x121212, 0xf4f4f4), supportsOpacity: false)
                        ColorPicker("Subhead", selection: color("text-soft", 0x3d3d3d, 0xcfcfcf), supportsOpacity: false)
                        ColorPicker("Secondary text", selection: color("text-muted", 0x6b6b6b, 0x9a9a9a), supportsOpacity: false)
                        Button("Reset Colors") { model.setColors(nil) }.disabled(model.options.colors == nil)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 12)
            }
        }
        // Extend the button through the grouped form’s 10-point row margins.
        .padding(-10)
        Menu("Saved Styles") {
            Button("Save Current Style…") { name = ""; naming = true }
            let keys = styles.keys.sorted()
            if !keys.isEmpty {
                Divider()
                ForEach(keys, id: \.self) { key in
                    Button(key) { if let style = styles[key] { model.applyStyle(style) } }
                }
                Menu("Remove Style") {
                    ForEach(keys, id: \.self) { key in Button(key) { save(key, nil) } }
                }
            }
        }
        .alert("Save Style", isPresented: $naming) {
            let key = name.trimmingCharacters(in: .whitespacesAndNewlines)
            TextField("Style name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button(styles[key] == nil ? "Save" : "Replace") { save(key, model.options) }.disabled(key.isEmpty)
        } message: {
            Text("Save the theme, treatment, logo shadow, colors, typography mode, font choices and sizes on this Mac.")
        }
    }
}

struct StandardStylePicker: View {
    @EnvironmentObject private var model: AppModel

    private func color(_ rgb: UInt32) -> Color {
        Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255,
              blue: Double(rgb & 255) / 255)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(StandardStyle.allCases, id: \.self) { style in
                    let selected = model.options.standardStyle == style
                    let light = model.options.theme == .light
                    Button {
                        model.standardStyle.wrappedValue = style
                    } label: {
                        VStack(spacing: 2) {
                            Text("Aa").font(.custom(style.design.previewFace, fixedSize: 25))
                                .frame(height: 32).accessibilityHidden(true)
                            Text(style.rawValue).font(.caption.weight(.medium))
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                        .foregroundStyle(color(light ? 0x161616 : 0xf4f4f4))
                        .background(color(light ? 0xffffff : 0x131313), in: RoundedRectangle(cornerRadius: 8))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.accentColor : .secondary.opacity(0.3), lineWidth: selected ? 2 : 1)
                        }
                        .overlay(alignment: .topTrailing) {
                            if selected {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, Color.accentColor)
                                    .padding(5).accessibilityHidden(true)
                            }
                        }
                    }.buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            let design = model.options.standardStyle.design
            Text("\(design.headline.family) / \(design.body.family)").font(.caption).foregroundStyle(.secondary)
            if model.options.standardInks != nil || !model.options.sizes.isEmpty {
                Button("Reset Sizes and Colors to Preset") { model.resetDesignOverrides() }
                    .controlSize(.small)
            }
        }
    }
}
