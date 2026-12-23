import SwiftUI
import UniformTypeIdentifiers
import ArticleCardCore

/// Sidebar of saved publications on the left, the card and its options on the right.
struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    @State private var columns: NavigationSplitViewVisibility = .detailOnly

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
        } detail: {
            CardEditorView()
        }
        .onChange(of: model.cardID) { _, _ in columns = .detailOnly }
        .onChange(of: model.hasCard) { _, active in
            if !active { columns = .detailOnly }
        }
        // Drop a link anywhere on the window to start a card.
        .onDrop(of: [.url, .plainText], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            if provider.canLoadObject(ofClass: URL.self) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, !url.isFileURL else { return }
                    Task { @MainActor in model.start(with: url.absoluteString) }
                }
                return true
            }
            _ = provider.loadObject(ofClass: String.self) { text, _ in
                guard let text else { return }
                Task { @MainActor in model.start(with: text) }
            }
            return true
        }
        .sheet(item: $model.removalCandidate) { publication in
            RemoveSheet(publication: publication)
        }
        .sheet(isPresented: $model.showingAddPublication) {
            AddPublicationSheet()
        }
    }
}

/// Destructive actions ask first, in a sheet.
private struct RemoveSheet: View {
    @EnvironmentObject private var model: AppModel
    let publication: Publication

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Remove \u{201C}\(publication.name)\u{201D} from the library?")
                .font(.headline)
            Text("Its saved logo and fonts will be removed. Cards from \(publication.domain) will pull a logo from the page again.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.removalCandidate = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Remove", role: .destructive) { model.confirmRemoval() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 8)
        }
        .padding(20)
        .frame(width: 420)
    }
}

private struct AddPublicationSheet: View {
    @EnvironmentObject private var model: AppModel
    @State private var domain = ""
    @State private var name = ""
    @State private var logo: Data?
    @State private var logoName = ""
    @State private var message = ""

    private var cleanDomain: String {
        let text = domain.trimmingCharacters(in: .whitespaces)
        return Domain.normalise(URL(string: text.contains("://") ? text : "https://" + text)?.host ?? text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add a Publication").font(.headline)
            Form {
                TextField("Website:", text: $domain, prompt: Text("nytimes.com"))
                TextField("Name:", text: $name, prompt: Text("The New York Times"))
                LabeledContent("Logo:") {
                    HStack {
                        Button("Choose…") { choose() }
                        Text(logoName.isEmpty ? "PNG or SVG, ideally with a transparent background" : logoName)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            if !message.isEmpty {
                Label(message, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.showingAddPublication = false }
                    .keyboardShortcut(.cancelAction)
                Button("Add") {
                    guard Domain.isValid(cleanDomain) else { message = "Enter a website such as nytimes.com."; return }
                    guard let logo else { message = "Choose a logo file."; return }
                    model.addPublication(domain: cleanDomain, name: name.trimmingCharacters(in: .whitespaces), logo: logo)
                    model.showingAddPublication = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .svg, .jpeg, .webP, .gif]
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        logo = data
        logoName = url.lastPathComponent
        message = ""
    }
}
