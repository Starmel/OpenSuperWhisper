import SwiftUI

@MainActor
final class TinyDownloads: ObservableObject {
    static let shared = TinyDownloads()
    @Published private(set) var installed = TinyCatalog.installed()
    @Published private(set) var downloading: String?
    @Published private(set) var progress = 0.0
    @Published var error: String?
    private var task: Task<Void, Never>?

    func download(_ pack: TinyAsset) {
        guard task == nil else { return }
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
            TranscriptionService.shared.reloadEngine()
            NotificationCenter.default.post(name: .appPreferencesLanguageChanged, object: nil)
        }
    }
}

struct TinyCatalogView: View {
    @ObservedObject private var store = TinyDownloads.shared
    @Binding var language: String
    @State private var query = ""
    @State private var removal: TinyAsset?
    @State private var showPacks = false
    @State private var pendingLanguage: String?
    @AppStorage(TinyDictationMode.key) private var mode = TinyDictationMode.typing

    private var languages: [String] {
        let local = Locale.preferredLanguages.first?.prefix(2) ?? "en"
        let available = Set(store.installed.flatMap(\.languages))
        func rank(_ code: String) -> Int {
            if available.contains(code) { return 0 }
            return code.hasPrefix(local) ? 1 : 2
        }
        return TinyCatalog.languages(TinyCatalog.packs).dropFirst().filter { code in
            query.isEmpty || code.localizedCaseInsensitiveContains(query) ||
                TinyCatalog.name(code).localizedCaseInsensitiveContains(query) ||
                Locale.current.localizedString(forIdentifier: code)?.localizedCaseInsensitiveContains(query) == true
        }.sorted { rank($0) < rank($1) }
    }

    private var modeDescription: String {
        switch mode {
        case .standard: return "Transcribe after recording stops."
        case .preview: return "See words as you speak. Paste once when you stop."
        case .typing: return "Dictate with the shortcut to insert confirmed phrases in supported fields. Esc leaves inserted text in place."
        }
    }

    private var visible: [TinyAsset] {
        let local = Locale.preferredLanguages.first?.prefix(2) ?? "en"
        let downloaded = Set(store.installed.map(\.id))
        func rank(_ pack: TinyAsset) -> Int {
            if downloaded.contains(pack.id) { return 0 }
            if pack.id == "en-ru-uk.tzf" && local == "en" { return 1 }
            return pack.languages.contains { $0.hasPrefix(local) } ? 2 : 3
        }
        return TinyCatalog.packs.filter { pack in
            query.isEmpty || pack.id.localizedCaseInsensitiveContains(query) || pack.languages.contains {
                TinyCatalog.name($0).localizedCaseInsensitiveContains(query) ||
                Locale.current.localizedString(forIdentifier: $0)?.localizedCaseInsensitiveContains(query) == true
            }
        }.sorted {
            let lhs = (rank($0), TinyCatalog.name($0.languages[0]), $0.id)
            let rhs = (rank($1), TinyCatalog.name($1.languages[0]), $1.id)
            return lhs < rhs
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Dictation mode", selection: $mode) {
                ForEach(TinyDictationMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            Text(modeDescription)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if mode != .standard && !AppPreferences.shared.autoPasteTranscription {
                Text("Auto-paste is off. Only a preview will be shown.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Divider()
            HStack {
                Picker("Browse", selection: $showPacks) {
                    Text("Languages").tag(false)
                    Text("Packs").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 198)
                Spacer()
                Text("\(store.installed.count) of \(TinyCatalog.packs.count) packs installed")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if store.installed.isEmpty {
                Text("The first download includes 6.5 MB of shared speech and language tools.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("Language", selection: $language) {
                    ForEach(TinyCatalog.languages(store.installed), id: \.self) { code in
                        Text(TinyCatalog.name(code)).tag(code)
                    }
                }
                if language == "auto" {
                    Text("Detect one language per recording from installed packs.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search languages", text: $query).textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Clear search")
                }
            }
            .padding(8).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            if let error = store.error {
                Text(error).font(.callout).foregroundStyle(.red)
            }
            if showPacks ? visible.isEmpty : languages.isEmpty {
                Text("No matching languages").foregroundStyle(.secondary)
            }
            LazyVStack(spacing: 8) {
                if showPacks {
                    ForEach(visible) { pack in row(pack) }
                } else {
                    ForEach(languages, id: \.self) { code in
                        if let pack = TinyCatalog.pack(for: code, installed: store.installed) {
                            row(pack, code: code)
                        }
                    }
                }
            }
            Link("tinyASR · GPLv3+ · Source and licenses", destination: URL(string: "https://github.com/dkaraush/tinyasr")!)
                .font(.caption)
        }
        .onChange(of: store.downloading) { _, value in
            guard value == nil, let pendingLanguage else { return }
            if TinyCatalog.languages(store.installed).contains(pendingLanguage) {
                language = pendingLanguage
            }
            self.pendingLanguage = nil
        }
        .onChange(of: store.installed.map(\.id)) { _, _ in
            if !TinyCatalog.languages(store.installed).contains(language) { language = "auto" }
        }
        .alert("Remove language pack?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { pack in
            Button("Remove", role: .destructive) { store.remove(pack) }
            Button("Cancel", role: .cancel) {}
        } message: { pack in
            Text(pack.languages.map(TinyCatalog.name).joined(separator: ", "))
        }
    }

    private func row(_ pack: TinyAsset, code: String? = nil) -> some View {
        let installed = store.installed.contains { $0.id == pack.id }
        let title = code.map(TinyCatalog.name) ?? pack.languages.map(TinyCatalog.name).joined(separator: ", ")
        let size = ByteCountFormatter.string(fromByteCount: pack.bytes, countStyle: .file)
        let detail = code != nil && pack.languages.count > 1
            ? " · " + pack.languages.joined(separator: " / ").uppercased() : ""
        return HStack(spacing: 12) {
            Image(systemName: installed ? "checkmark.circle.fill" : "globe")
                .font(.title2).foregroundStyle(installed ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                if store.downloading == pack.id {
                    ProgressView(value: store.progress)
                } else {
                    Text((installed ? "Installed" : size) + detail)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if installed, let code {
                Button(language == code ? "Selected" : "Use") { language = code }
                    .disabled(language == code)
            } else if installed {
                Button { removal = pack } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).accessibilityLabel("Remove \(title)")
                    .disabled(store.downloading != nil)
            } else if store.downloading == pack.id {
                Button("Cancel") { store.cancel() }
            } else {
                Button(code == nil ? "Download" : "Download & Use") {
                    pendingLanguage = code
                    store.download(pack)
                }.disabled(store.downloading != nil)
            }
        }
        .padding(12)
        .background(Color(.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }
}
