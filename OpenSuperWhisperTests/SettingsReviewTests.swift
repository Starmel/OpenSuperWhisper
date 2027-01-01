import FluidAudio
import XCTest
@testable import OpenSuperWhisper

@MainActor
final class EngineSettingsTests: XCTestCase {
    private func asset(_ id: String, _ languages: [String]) -> TinyAsset {
        TinyAsset(id: id, bytes: 1, unpacked: 1, sha256: "", languages: languages)
    }

    func testMissingModelIsReportedWithTheNextStepInsteadOfDownloading() async {
        let service = TranscriptionService(selection: .init(engine: "whisper", modelPath: "/nonexistent.bin", modelVersion: ""))
        do {
            try await service.waitUntilReady()
            XCTFail("A missing model must not load")
        } catch {}
        XCTAssertEqual(service.loadingError, TranscriptionError.modelNotInstalled("Whisper").localizedDescription)
        XCTAssertTrue(service.loadingError?.contains("Settings → Model") == true)
    }

    func testAsianAutocorrectIsOfferedWheneverItCanApply() {
        let russian = asset("ru", ["en", "ru"]), chinese = asset("zh", ["zh-Hans"])
        XCTAssertTrue(SettingsView.showsAsianAutocorrect(engine: "whisper", language: "ja", installed: []))
        XCTAssertFalse(SettingsView.showsAsianAutocorrect(engine: "whisper", language: "ru", installed: [chinese]))
        XCTAssertFalse(SettingsView.showsAsianAutocorrect(engine: "tinyasr", language: "auto", installed: [russian]))
        XCTAssertTrue(SettingsView.showsAsianAutocorrect(engine: "tinyasr", language: "auto", installed: [russian, chinese]))
    }

    func testInstalledPacksAreSummarizedByLanguage() {
        XCTAssertEqual(TinyLanguageList.installedSummary([asset("a", ["en", "ru", "uk"])]),
                       "Installed: English, Russian, Ukrainian")
        XCTAssertEqual(TinyLanguageList.installedSummary([]), "Download a language to start dictating")
    }

    func testDownloadedLanguageIsSelectedWhateverEngineIsActive() {
        let prefs = AppPreferences.shared
        let (engine, language, variants, whisper) = (prefs.selectedEngine, prefs.tinyLanguage, prefs.tinyVariants, prefs.whisperLanguage)
        defer {
            prefs.selectedEngine = engine
            prefs.tinyLanguage = language
            prefs.tinyVariants = variants
        }
        prefs.selectedEngine = "whisper"
        prefs.selectTinyLanguage("vi")
        XCTAssertEqual(prefs.tinyLanguage, "vi")
        XCTAssertEqual(prefs.tinyVariants.first, "vi")
        XCTAssertEqual(prefs.whisperLanguage, whisper)
    }

    func testUnsupportedLanguageIsReplacedWithANotice() {
        let prefs = AppPreferences.shared
        let saved = (prefs.selectedEngine, prefs.fluidAudioModelVersion, prefs.whisperLanguage)
        defer { (prefs.selectedEngine, prefs.fluidAudioModelVersion, prefs.whisperLanguage) = saved }
        prefs.selectedEngine = "fluidaudio"
        prefs.fluidAudioModelVersion = "v2"
        prefs.whisperLanguage = "ru"
        let viewModel = SettingsViewModel()
        XCTAssertEqual(viewModel.selectedLanguage, "en")
        XCTAssertTrue(viewModel.languageNotice?.contains("Russian") == true)
        viewModel.selectedLanguage = "en"
        XCTAssertNil(viewModel.languageNotice, "Choosing a language dismisses the notice")
    }

    func testParakeetModelsAreDeletedFromTheFolderTheyAreReadFrom() throws {
        var removed: [URL] = []
        let viewModel = SettingsViewModel(removeItem: { removed.append($0) })
        let model = try XCTUnwrap(viewModel.downloadableFluidAudioModels.first { $0.version != viewModel.fluidAudioModelVersion })
        try viewModel.deleteFluidAudioModel(model)
        let folder = AsrModels.defaultCacheDirectory(for: model.version == "v2" ? .v2 : .v3)
        XCTAssertEqual(removed, [folder])
        if model.isDownloaded { XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path)) }
    }
}

/// Changes the selected Whisper model, like the other Whisper* tests.
@MainActor
final class WhisperModelDeletionTests: XCTestCase {
    func testDeletingTheModelInUseSwitchesToAnotherOneOrClearsTheSelection() throws {
        let prefs = AppPreferences.shared
        let saved = prefs.selectedWhisperModelPath
        defer { prefs.selectedWhisperModelPath = saved }

        var removed: [String] = []
        let viewModel = SettingsViewModel(removeItem: { removed.append($0.lastPathComponent) })
        let models = SettingsDownloadableModels.availableModels
        let urls = models.prefix(2).map { URL(fileURLWithPath: "/models/\($0.filename)") }
        viewModel.availableModels = urls
        viewModel.selectedModelURL = urls[0]

        try viewModel.deleteModel(models[0])
        XCTAssertEqual(viewModel.selectedModelURL, urls[1])
        XCTAssertEqual(prefs.selectedWhisperModelPath, urls[1].path)

        try viewModel.deleteModel(models[1])
        XCTAssertNil(viewModel.selectedModelURL)
        XCTAssertNil(prefs.selectedWhisperModelPath)
        XCTAssertEqual(removed, models.prefix(2).map(\.filename))
    }

    func testFailedDeletionKeepsTheSelection() {
        let prefs = AppPreferences.shared
        let saved = prefs.selectedWhisperModelPath
        defer { prefs.selectedWhisperModelPath = saved }
        let viewModel = SettingsViewModel(removeItem: { _ in throw CocoaError(.fileWriteNoPermission) })
        let model = SettingsDownloadableModels.availableModels[0]
        let url = URL(fileURLWithPath: "/models/\(model.filename)")
        viewModel.selectedModelURL = url
        XCTAssertThrowsError(try viewModel.deleteModel(model))
        XCTAssertEqual(viewModel.selectedModelURL, url)
    }
}
