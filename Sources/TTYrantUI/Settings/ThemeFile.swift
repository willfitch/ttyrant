import PluginHost
import SwiftUI
import TTYrantKit
import UniformTypeIdentifiers

/// A file with themes to import: TTYrant's own, VS Code's or iTerm2's.
enum ThemeFile {
    static let types: [UTType] = [.json] + ["vsix", "itermcolors"].compactMap { UTType(filenameExtension: $0) }

    /// The themes in the file. Only an extension can have more than one, and
    /// some that cannot be used.
    static func read(_ url: URL) async throws -> [VSCodeExtension.Entry] {
        try await Task.detached(priority: .userInitiated) {
            let name = url.deletingPathExtension().lastPathComponent
            switch url.pathExtension.lowercased() {
            case "vsix":
                return try VSCodeExtension { ZipArchive.file($0, in: url) }.themes
            case "itermcolors":
                let theme = try Theme(iTermColors: Data(contentsOf: url), fileName: name)
                return [VSCodeExtension.Entry(name: theme.name, theme: .success(theme))]
            default:
                let folder = url.deletingLastPathComponent()
                let theme = try Theme(json: Data(contentsOf: url), fileName: name) {
                    try? Data(contentsOf: folder.appendingPathComponent($0))
                }
                return [VSCodeExtension.Entry(name: theme.name, theme: .success(theme))]
            }
        }.value
    }
}

/// The themes of an extension with several.
struct ThemeChoice: Identifiable {
    let id = UUID()
    let fileName: String
    let themes: [VSCodeExtension.Entry]
}

/// Asks which themes of an extension to import.
struct ThemeChoiceSheet: View {
    let choice: ThemeChoice
    /// Called with those picked, or none when the user cancels.
    let answer: ([Theme]) -> Void
    @State private var picked: Set<Int> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Import which themes?").font(.title2.bold())
                Text(choice.fileName).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(choice.themes.indices, id: \.self) { index in row(index) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 400)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { answer([]) }.keyboardShortcut(.cancelAction)
                Button("Import") { answer(picked.sorted().compactMap { try? choice.themes[$0].theme.get() }) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(picked.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    @ViewBuilder private func row(_ index: Int) -> some View {
        let entry = choice.themes[index]
        switch entry.theme {
        case .success(let theme):
            Toggle(isOn: Binding(
                get: { picked.contains(index) }, set: { if $0 { picked.insert(index) } else { picked.remove(index) } })
            ) {
                HStack(spacing: 8) {
                    ThemePicture(colors: theme.dark)
                    Text(entry.name)
                }
            }
        case .failure(let problem):
            Toggle(isOn: .constant(false)) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.name)
                    Text(problem.message).font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(true)
        }
    }
}
