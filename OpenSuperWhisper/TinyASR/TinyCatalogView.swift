import SwiftUI

@MainActor
final class TinyDownloads: ObservableObject {
    static let shared = TinyDownloads()
    @Published private(set) var installed = TinyCatalog.installed()
    @Published private(set) var downloading: String?
    @Published private(set) var progress = 0.0
    @Published var error: String?
    /// The language being downloaded; selected once its pack is installed.
    private(set) var pendingLanguage: String?
    @Published private(set) var installedLanguage: String?
    private var task: Task<Void, Never>?

    func download(_ pack: TinyAsset, use language: String) {
        guard task == nil else { return }
        pendingLanguage = language
        downloading = pack.id
        progress = 0
        error = nil
        task = Task {
            defer {
                downloading = nil
                task = nil
                refresh()
            }
            do {
                try await TinyInstaller.install(pack) { value in
                    Task { @MainActor in
                        if self.downloading == pack.id { self.progress = max(self.progress, min(1, value)) }
                    }
                }
                // Done here, not by a screen, so closing Settings does not
                // lose the choice. `refresh` then announces it.
                AppPreferences.shared.selectTinyLanguage(language)
                installedLanguage = language
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func cancel() { task?.cancel() }

    func remove(_ pack: TinyAsset) {
        do {
            try FileManager.default.removeItem(at: TinyCatalog.directory.appendingPathComponent(pack.id))
            refresh()
        } catch { self.error = error.localizedDescription }
    }

    private func refresh() {
        installed = TinyCatalog.installed()
        let prefs = AppPreferences.shared
        if !TinyCatalog.languages(installed).contains(prefs.tinyLanguage) { prefs.tinyLanguage = "auto" }
        if prefs.selectedEngine == "tinyasr" {
            if installed.isEmpty { TranscriptionService.shared.unloadEngine() }
            else { TranscriptionService.shared.reloadEngine() }
            NotificationCenter.default.post(name: .appPreferencesLanguageChanged, object: nil)
        }
    }
}

struct TinyModePicker: View {
    @AppStorage(TinyDictationMode.key) private var mode = TinyDictationMode.typing

    private var description: String {
        switch mode {
        case .standard: return "Transcribe after recording stops."
        case .preview: return "See words as you speak. Paste once when you stop."
        case .typing: return "Insert confirmed phrases while you speak with the shortcut. Esc leaves inserted text in place."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Dictation mode", selection: $mode) {
                ForEach(TinyDictationMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            Text(description)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if mode != .standard && !AppPreferences.shared.autoPasteTranscription {
                Text("Auto-paste is off. Only a preview will be shown.")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }
}

struct TinyLanguagePicker: View {
    @ObservedObject private var store = TinyDownloads.shared
    @Binding var language: String

    var body: some View {
        Picker(selection: $language) {
            ForEach(TinyCatalog.languages(store.installed), id: \.self) { code in
                Text(TinyCatalog.name(code)).tag(code)
            }
        } label: {
            Text("Language")
            if language == "auto" { Text("Detects one language per recording") }
        }
    }
}

struct TinyDownloadProgressRow: View {
    @ObservedObject private var store = TinyDownloads.shared

    var body: some View {
        if store.downloading != nil {
            HStack(spacing: 12) {
                ProgressView(value: store.progress) {
                    Text("Downloading \(store.pendingLanguage.map(TinyCatalog.name) ?? "language pack")…")
                }
                Button("Cancel") { store.cancel() }
            }
        }
        if let error = store.error {
            Text(error).font(.callout).foregroundStyle(.red)
        }
    }
}

/// One searchable list: installed packs first, then languages to download.
struct TinyLanguageList: View {
    @ObservedObject private var store = TinyDownloads.shared
    @State private var query = ""
    @State private var removal: TinyAsset?

    static func matches(_ code: String, _ query: String) -> Bool {
        query.isEmpty || code.localizedCaseInsensitiveContains(query) ||
            TinyCatalog.name(code).localizedCaseInsensitiveContains(query) ||
            Locale.current.localizedString(forIdentifier: code)?.localizedCaseInsensitiveContains(query) == true
    }

    /// Languages that still need a download, the user's own ones first.
    static func available(installed: [TinyAsset], query: String,
                          local: String = String(Locale.preferredLanguages.first?.prefix(2) ?? "en")) -> [String] {
        let present = Set(installed.flatMap(\.languages))
        let codes = TinyCatalog.languages(TinyCatalog.packs).dropFirst().filter {
            !present.contains($0) && matches($0, query)
        }
        return codes.filter { $0.hasPrefix(local) } + codes.filter { !$0.hasPrefix(local) }
    }

    var body: some View {
        let installed = store.installed.filter { $0.languages.contains { Self.matches($0, query) } }
        let available = Self.available(installed: store.installed, query: query)

        Section {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search", text: $query, prompt: Text("Search languages"))
                    .textFieldStyle(.plain).labelsHidden()
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel("Clear search")
                }
            }
            TinyDownloadProgressRow()
            if installed.isEmpty && available.isEmpty {
                Text("No matching languages").foregroundStyle(.secondary)
            }
        }

        if !installed.isEmpty {
            Section {
                ForEach(installed) { pack in
                    let title = pack.languages.map(TinyCatalog.name).joined(separator: ", ")
                    row(title, detail: size(pack)) {
                        Button { removal = pack } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .help("Remove")
                            .accessibilityLabel("Remove \(title)")
                            .disabled(store.downloading != nil)
                    }
                }
            } header: {
                Text("Installed").fontWeight(.semibold)
            }
            .alert("Remove language pack?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                   presenting: removal) { pack in
                Button("Remove", role: .destructive) { store.remove(pack) }
                Button("Cancel", role: .cancel) {}
            } message: { pack in
                Text(pack.languages.map(TinyCatalog.name).joined(separator: ", "))
            }
        }

        if !available.isEmpty {
            Section {
                ForEach(available, id: \.self) { code in
                    if let pack = TinyCatalog.pack(for: code, installed: store.installed) {
                        row(TinyCatalog.name(code),
                            detail: size(pack) + Self.others(in: pack, than: code)) {
                            Button("Download & Use") { store.download(pack, use: code) }
                                .disabled(store.downloading != nil)
                        }
                    }
                }
            } header: {
                Text("Available").fontWeight(.semibold)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if store.installed.isEmpty {
                        Text("The first download includes 6.5 MB of shared speech and language tools.")
                    }
                    Link("tinyASR · GPLv3+ · Source and licenses",
                         destination: URL(string: "https://github.com/dkaraush/tinyasr")!)
                }
                .font(.caption)
            }
        }
    }

    static func installedSummary(_ packs: [TinyAsset]) -> String {
        let names = TinyCatalog.languages(packs).dropFirst().map(TinyCatalog.name)
        guard !names.isEmpty else { return "Download a language to start dictating" }
        let more = names.count > 4 ? " and \(names.count - 4) more" : ""
        return "Installed: " + names.prefix(4).joined(separator: ", ") + more
    }

    /// Names the other languages of a pack, shortened to keep rows readable.
    static func others(in pack: TinyAsset, than code: String) -> String {
        let names = pack.languages.filter { $0 != code }.map(TinyCatalog.name)
        guard !names.isEmpty else { return "" }
        let more = names.count > 3 ? " and \(names.count - 3) more" : ""
        return " · also " + names.prefix(3).joined(separator: ", ") + more
    }

    private func size(_ pack: TinyAsset) -> String {
        ByteCountFormatter.string(fromByteCount: pack.bytes, countStyle: .file)
    }

    private func row(_ title: String, detail: String, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fixedSize(horizontal: false, vertical: true)
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            action()
        }
    }
}

/// tinyASR setup during first launch.
struct TinyCatalogView: View {
    @ObservedObject private var store = TinyDownloads.shared
    @Binding var language: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TinyModePicker()
            Divider()
            if !store.installed.isEmpty { TinyLanguagePicker(language: $language) }
            TinyLanguageList()
        }
        // Onboarding keeps its choice until Continue is pressed.
        .onChange(of: store.installedLanguage) { _, value in
            if let value { language = value }
        }
        .onChange(of: store.installed.map(\.id)) { _, _ in
            if !TinyCatalog.languages(store.installed).contains(language) { language = "auto" }
        }
    }
}
