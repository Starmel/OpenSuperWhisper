import Foundation
import FluidAudio

/// Cohere Transcribe 2.0 and 2.0 Nano, running on device through FluidAudio's CoreML pipeline.
class CohereEngine: TranscriptionEngine {
    var engineName: String { "Cohere" }

    static let supportedLanguages = ["auto"] + CohereAsrConfig.Language.allCases.map(\.rawValue)

    static var modelsRootDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models")
    }

    static func model(for version: String) -> CohereAsrConfig.Model {
        version == CohereAsrConfig.Model.transcribe2.rawValue ? .transcribe2 : .transcribe2Nano
    }

    private static func directory(for model: CohereAsrConfig.Model) -> URL {
        modelsRootDirectory.appendingPathComponent(model.repo.folderName)
    }

    // Written once every file is in place, so an interrupted download is not reported as complete.
    private static func completionMarker(for model: CohereAsrConfig.Model) -> URL {
        directory(for: model).appendingPathComponent(".download-complete")
    }

    static func isModelDownloaded(version: String) -> Bool {
        let model = model(for: version)
        // Also check the files, so a partly deleted model can be downloaded again.
        let files = ModelNames.CohereTranscribe.requiredModelsWithWordTimestamps
            .map { directory(for: model).appendingPathComponent($0) }
        return ([completionMarker(for: model)] + files).allSatisfy {
            FileManager.default.fileExists(atPath: $0.path)
        }
    }

    static func downloadModel(version: String, progressHandler: ProgressHandler?) async throws {
        let model = model(for: version)
        try await ModelHub.download(model.repo, to: modelsRootDirectory, progressHandler: progressHandler)
        try Data().write(to: completionMarker(for: model))
    }

    private let version: String
    private var models: CoherePipeline.LoadedModels?

    var isModelLoaded: Bool { models != nil }

    init(modelVersion: String) {
        version = modelVersion
    }

    func initialize() async throws {
        // The models are large, so they are only downloaded from Settings, never implicitly.
        guard Self.isModelDownloaded(version: version) else {
            throw CohereModelNotDownloadedError()
        }

        let model = Self.model(for: version)
        let directory = Self.directory(for: model)
        models = try await CoherePipeline.loadModels(
            encoderDir: directory, decoderDir: directory, vocabDir: directory,
            model: model, wordTimestamps: false)
    }

    func transcribeAudio(url: URL, settings: Settings) async throws -> String {
        guard let models else { throw TranscriptionError.contextInitializationFailed }

        let samples = try AudioConverter().resampleAudioFile(url)
        let result = try await CoherePipeline().transcribeLong(
            audio: samples, models: models,
            // nil ("auto") lets the model detect the language.
            language: CohereAsrConfig.Language(rawValue: settings.selectedLanguage),
            transcriptMode: .clean,
            // Cut long audio at pauses; the default overlapping windows can drop words when stitched.
            chunking: .pauseAligned(maxSeconds: 20))

        var text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if settings.shouldApplyAsianAutocorrect && !text.isEmpty {
            text = AutocorrectWrapper.format(text)
        }
        return text
    }

    // TranscriptionService also cancels the Swift task, which the Cohere decode loop checks.
    func cancelTranscription() {}

    func getSupportedLanguages() -> [String] { Self.supportedLanguages }
}

struct CohereModelNotDownloadedError: LocalizedError {
    var errorDescription: String? {
        "The Cohere model is not downloaded yet. Download it in Settings → Model."
    }
}
