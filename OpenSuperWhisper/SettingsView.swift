import FluidAudio
import SwiftUI

/// Pages of the Settings sidebar, in display order.
enum SettingsSection: String, CaseIterable, Identifiable {
    case general, shortcuts, model, transcription, history, advanced

    static let storageKey = "settingsSection"

    /// The page that was open last time.
    static var lastViewed: Self {
        UserDefaults.standard.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .general
    }

    var id: Self { self }

    var title: String { rawValue.capitalized }

    /// SF Symbols name.
    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .shortcuts: return "keyboard"
        case .model: return "cpu"
        case .transcription: return "text.bubble"
        case .history: return "clock.arrow.circlepath"
        case .advanced: return "slider.horizontal.3"
        }
    }
}

struct SettingsView: View {
    @StateObject private var viewModel = SettingsViewModel.current()
    @StateObject private var permissionsManager = PermissionsManager()
    @ObservedObject private var tiny = TinyDownloads.shared
    @Environment(\.dismiss) var dismiss
    @AppStorage(TinyDictationMode.key) private var tinyMode = TinyDictationMode.typing
    @State private var section: SettingsSection
    /// The language list opens over the current page, so Back returns to it.
    @State private var showsLanguagePacks: Bool

    init(section: SettingsSection? = nil, showsLanguagePacks: Bool = false) {
        _section = State(initialValue: section ?? .lastViewed)
        _showsLanguagePacks = State(initialValue: showsLanguagePacks)
    }

    private var sheetSize: CGSize {
        let visibleFrame = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        return CGSize(width: min(720, visibleFrame.width - 40), height: min(640, visibleFrame.height - 60))
    }

    private func open(_ newSection: SettingsSection) {
        section = newSection
        showsLanguagePacks = false
        UserDefaults.standard.set(newSection.rawValue, forKey: SettingsSection.storageKey)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 180)

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                header

                Form { sectionContent }
                    .formStyle(.grouped)
                    // A new page starts at the top.
                    .id(showsLanguagePacks ? "languages" : section.rawValue)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider()

                HStack {
                    Spacer()
                    Button("Done") {
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                }
                .padding(.horizontal)
                .padding(.vertical, 12)
            }
        }
        .frame(width: sheetSize.width, height: sheetSize.height)
        .background(Color(.windowBackgroundColor))
        .onAppear {
            if viewModel.selectedEngine == "fluidaudio" {
                viewModel.initializeFluidAudioModels()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .appPreferencesLanguageChanged)) { _ in
            let language = AppPreferences.shared.transcriptionLanguage
            if viewModel.selectedLanguage != language { viewModel.selectedLanguage = language }
        }
        .onChange(of: viewModel.selectedEngine) { _, newEngine in
            if newEngine == "fluidaudio" {
                viewModel.initializeFluidAudioModels()
            }
        }
        .onChange(of: viewModel.selectedModelURL) { _, newURL in
            if viewModel.selectedEngine == "whisper", let modelPath = newURL?.path {
                Task { @MainActor in
                    TranscriptionService.shared.reloadModel(with: modelPath)
                }
            }
        }
    }

    // MARK: - Navigation

    private var sidebar: some View {
        List(selection: Binding<SettingsSection?>(
            get: { section },
            // Clicking the empty area must not leave the page blank.
            set: { if let newValue = $0 { open(newValue) } }
        )) {
            ForEach(SettingsSection.allCases) { item in
                Label {
                    Text(item.title).foregroundStyle(Color.primary)
                } icon: {
                    Image(systemName: item.icon)
                }
                .padding(.vertical, 4)
                .tag(item)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, alignment: .leading) {
            Link(destination: URL(string: "https://github.com/Starmel/OpenSuperWhisper")!) {
                Label("GitHub", systemImage: "star")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .padding(16)
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if showsLanguagePacks {
                Button { showsLanguagePacks = false } label: {
                    Image(systemName: "chevron.left").fontWeight(.semibold)
                }
                .help("Back to \(section.title)")
                .accessibilityLabel("Back to \(section.title)")
            }
            Text(showsLanguagePacks ? "Language Packs" : section.title)
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .frame(height: 44)
    }

    @ViewBuilder
    private var sectionContent: some View {
        if showsLanguagePacks {
            TinyLanguageList()
        } else {
            switch section {
            case .general: generalSettings
            case .shortcuts: shortcutSettings
            case .model: modelSettings
            case .transcription: transcriptionSettings
            case .history: historySettings
            case .advanced: advancedSettings
            }
        }
    }

    private func folderRow(_ title: String, url: URL) -> some View {
        LabeledContent {
            Button("Show in Finder") {
                // The folder appears with the first download.
                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                NSWorkspace.shared.open(url)
            }
        } label: {
            Text(title)
            Text((url.path as NSString).abbreviatingWithTildeInPath)
                .textSelection(.enabled)
        }
    }

    // MARK: - General

    @ViewBuilder
    private var generalSettings: some View {
        Section("Application") {
            Toggle(isOn: $viewModel.startHiddenInMenuBar) {
                Text("Start hidden in menu bar")
                Text("Launch without opening the main window; use the menu bar icon to open it")
            }
        }

        Section("Clipboard & Paste") {
            Toggle(isOn: $viewModel.autoCopyToClipboard) {
                Text("Copy to clipboard")
                Text("Keep transcription in clipboard after recording")
            }
            Toggle(isOn: $viewModel.autoPasteTranscription) {
                Text("Auto-paste transcription")
                Text("Automatically paste into the focused app")
            }
        }
    }

    // MARK: - Shortcuts

    @ViewBuilder
    private var shortcutSettings: some View {
        ShortcutTriggerView(viewModel: viewModel, permissions: permissionsManager)

        Section("Recording Behavior") {
            Toggle(isOn: $viewModel.holdToRecord) {
                Text("Hold to record")
                Text("Hold the shortcut to record, release to stop")
            }
            Toggle(isOn: $viewModel.strictHoldToRecord) {
                Text("Hold only")
                Text("Record only while the shortcut is held; a short tap does nothing")
            }
            .disabled(!viewModel.holdToRecord)
            Toggle("Play sound when recording starts", isOn: $viewModel.playSoundOnRecordStart)
            Toggle(isOn: $viewModel.escCancelWithoutConfirmation) {
                Text("Cancel without confirmation")
                Text("Skip the double-Esc confirmation for recordings longer than 10 seconds")
            }
        }
    }

    // MARK: - Model

    private func engineCard(_ engine: String, _ title: String, _ subtitle: String, icon: String) -> some View {
        ChoiceCard(title: title, subtitle: subtitle, icon: icon, isSelected: viewModel.selectedEngine == engine) {
            if viewModel.selectedEngine != engine { viewModel.selectedEngine = engine }
        }
    }

    @ViewBuilder
    private var modelSettings: some View {
        Section("Speech Recognition Engine") {
            HStack(spacing: 10) {
                engineCard("fluidaudio", "Parakeet", "Fast, 25 languages", icon: "hare")
                engineCard("whisper", "Whisper", "Accurate, most options", icon: "waveform")
                engineCard("tinyasr", "tinyASR", "Small, shows text live", icon: "leaf")
            }
            .padding(.vertical, 4)

            if !viewModel.isSelectedEngineInstalled {
                Label(missingModelText, systemImage: "arrow.down.circle")
                    .foregroundStyle(.orange)
            }
            if let notice = viewModel.languageNotice {
                Label(notice, systemImage: "globe").foregroundStyle(.secondary)
            }
        }

        // Every engine has the same parts: models, memory, folder.
        Section("Models") {
            switch viewModel.selectedEngine {
            case "tinyasr":
                TinyDownloadProgressRow()
                languagePacksRow
            case "whisper":
                ForEach($viewModel.downloadableModels) { $model in
                    if SettingsDownloadableModels.isVisible(model,
                            selectedLanguage: viewModel.selectedLanguage,
                            systemLanguage: LanguageUtil.getSystemLanguage()) {
                        ModelDownloadItemView(model: $model, viewModel: viewModel)
                    }
                }
            default:
                ForEach($viewModel.downloadableFluidAudioModels) { $model in
                    FluidAudioModelDownloadItemView(model: $model, viewModel: viewModel)
                }
            }
        }

        Section("Memory") { ModelMemorySettingsView() }

        Section { folderRow("Models folder", url: modelsFolder) }
    }

    private var missingModelText: String {
        let action = viewModel.selectedEngine == "tinyasr" ? "Download a language pack" : "Download a model"
        return TranscriptionService.shared.isEngineLoaded
            ? "\(action) to use this engine. Until then, dictation keeps using the previous one."
            : "\(action) to start dictating."
    }

    private var modelsFolder: URL {
        switch viewModel.selectedEngine {
        case "tinyasr": return TinyCatalog.directory
        case "whisper": return WhisperModelManager.shared.modelsDirectory
        default: return AsrModels.defaultCacheDirectory(for: .v3).deletingLastPathComponent()
        }
    }

    private var languagePacksRow: some View {
        Button { showsLanguagePacks = true } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Language Packs")
                    Text(TinyLanguageList.installedSummary(tiny.installed))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Transcription

    /// With auto-detection tinyASR corrects whatever language it recognized.
    static func showsAsianAutocorrect(engine: String, language: String, installed: [TinyAsset]) -> Bool {
        func isAsian(_ code: String) -> Bool { Settings.asianLanguages.contains(String(code.prefix(2))) }
        if engine == "tinyasr" && language == "auto" {
            return installed.contains { $0.languages.contains(where: isAsian) }
        }
        return isAsian(language)
    }

    @ViewBuilder
    private var transcriptionSettings: some View {
        Section("Language") {
            Picker(selection: $viewModel.selectedLanguage) {
                ForEach(viewModel.supportedLanguages, id: \.self) { code in
                    Text(TinyCatalog.name(code)).tag(code)
                }
            } label: {
                Text("Transcription language")
                if viewModel.selectedEngine == "tinyasr" {
                    Text("Only languages from installed packs are listed")
                }
            }
            if viewModel.selectedEngine == "tinyasr" {
                Button("Add Languages…") { showsLanguagePacks = true }
            }
            if Self.showsAsianAutocorrect(engine: viewModel.selectedEngine, language: viewModel.selectedLanguage,
                                          installed: tiny.installed) {
                Toggle(isOn: $viewModel.useAsianAutocorrect) {
                    Text("Use Asian autocorrect")
                    if viewModel.selectedEngine == "tinyasr" && tinyMode == .typing {
                        Text("Not applied to text inserted by Live Typing")
                    }
                }
            }
        }

        if viewModel.selectedEngine == "tinyasr" {
            Section("Dictation Mode") { TinyModePicker() }
        }

        Section("Output") {
            if viewModel.selectedEngine != "fluidaudio" {
                Toggle("Show timestamps", isOn: $viewModel.showTimestamps)
            }
            if viewModel.selectedEngine == "whisper" {
                Toggle("Suppress blank audio", isOn: $viewModel.suppressBlankAudio)
            }
            Toggle(isOn: $viewModel.addSpaceAfterSentence) {
                Text("Add space after sentence")
                Text("Appends a space when transcription ends with punctuation")
            }
        }

        Section {
            TextEditor(text: $viewModel.initialPrompt)
                .font(.body)
                .scrollContentBackground(.hidden)
                .frame(height: 72)
                .disabled(viewModel.selectedEngine == "fluidaudio")
                .opacity(viewModel.selectedEngine == "fluidaudio" ? 0.5 : 1)
                .accessibilityLabel("Initial prompt")
        } header: {
            Text("Initial Prompt")
        } footer: {
            Text(viewModel.selectedEngine == "fluidaudio"
                 ? "Not used by Parakeet. Your prompt is saved and applies when you switch to Whisper or tinyASR."
                 : "Optional context for the model, such as vocabulary, names or style. It is a hint, not a set of cleanup rules.")
        }
    }

    // MARK: - History

    @ViewBuilder
    private var historySettings: some View {
        RecordingStorageSettingsView()
        Section { folderRow("Recordings folder", url: Recording.recordingsDirectory) }
    }

    // MARK: - Advanced

    private func sliderRow(_ title: String, value: Binding<Double>, help: String) -> some View {
        LabeledContent(title) {
            Slider(value: value, in: 0.0...1.0, step: 0.1)
                .labelsHidden()
                .accessibilityLabel(title)
            Text(String(format: "%.2f", value.wrappedValue))
                .monospacedDigit()
        }
        .help(help)
    }

    @ViewBuilder
    private var advancedSettings: some View {
        if viewModel.selectedEngine == "whisper" {
            VADSettingsView(threshold: $viewModel.vadThreshold)
        }

        // Parakeet reads none of the decoding settings.
        if viewModel.selectedEngine == "fluidaudio" {
            Section {
                Text("Parakeet has no advanced options. Whisper and tinyASR do.")
                    .foregroundStyle(.secondary)
            }
        } else {
            Section("Decoding") {
                Toggle(isOn: $viewModel.useBeamSearch) {
                    Text(viewModel.selectedEngine == "tinyasr" ? "Custom beam size" : "Use beam search")
                    Text(viewModel.selectedEngine == "tinyasr"
                         ? "Off: 4 beams" : "Can provide better results but is slower")
                }
                if viewModel.useBeamSearch {
                    Stepper(value: $viewModel.beamSize, in: 1...10) {
                        LabeledContent("Beam size", value: "\(viewModel.beamSize)")
                    }
                }
            }
        }

        if viewModel.selectedEngine == "whisper" {
            Section("Model Parameters") {
                sliderRow("Temperature", value: $viewModel.temperature,
                          help: "Higher values make the output more random")
                sliderRow("No speech threshold", value: $viewModel.noSpeechThreshold,
                          help: "Threshold for detecting speech vs. silence")
            }
        }
    }
}
