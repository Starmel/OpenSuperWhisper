import XCTest
@testable import OpenSuperWhisper

@MainActor
final class VADSettingsTests: XCTestCase {
    func testVADThresholdDefaultsPersistsAndReachesTranscriptionSettings() {
        let defaults = UserDefaults.standard
        let originalThreshold = defaults.object(forKey: "vadThreshold")
        let originalLanguage = defaults.object(forKey: "whisperLanguage")
        defer {
            defaults.set(originalThreshold, forKey: "vadThreshold")
            defaults.set(originalLanguage, forKey: "whisperLanguage")
        }
        defaults.removeObject(forKey: "vadThreshold")
        XCTAssertEqual(Settings().vadThreshold, 0.5)

        let viewModel = SettingsViewModel()
        XCTAssertEqual(viewModel.vadThreshold, 0.5)
        let noSpeechThreshold = viewModel.noSpeechThreshold
        viewModel.vadThreshold = 0.25
        XCTAssertEqual(defaults.double(forKey: "vadThreshold"), 0.25)
        XCTAssertEqual(SettingsViewModel().vadThreshold, 0.25)
        XCTAssertEqual(Settings().vadThreshold, 0.25)
        XCTAssertEqual(Settings().noSpeechThreshold, noSpeechThreshold)
    }
}

final class WhisperVADThresholdIntegrationTests: XCTestCase {
    func testLowerThresholdRetainsMoreQuietSpeechAndChangesRecognition() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let model = root.appendingPathComponent("ggml-tiny.en.bin")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: model.path), "tiny.en model not present")
        let engine = WhisperEngine(modelPath: model.path)
        try await engine.initialize()
        let converted = try await engine.convertAudioToPCM(fileURL: root.appendingPathComponent("jfk.wav"))
        let quiet = try XCTUnwrap(converted).map { $0 * 0.1 }
        let vadPath = try XCTUnwrap(WhisperEngine.vadModelPath)
        func speechLength(threshold: Float) throws -> Int64 {
            let vad = try XCTUnwrap(MyWhisperVadContext(modelPath: vadPath))
            return try XCTUnwrap(vad.speechSegments(in: quiet, threshold: threshold))
                .reduce(0) { $0 + $1.endCs - $1.startCs }
        }
        XCTAssertGreaterThan(try speechLength(threshold: 0.1), try speechLength(threshold: 0.9))
        var settings = Settings()
        settings.selectedLanguage = "en"
        settings.initialPrompt = ""
        settings.showTimestamps = false
        settings.useBeamSearch = false
        settings.temperature = 0
        settings.suppressBlankAudio = true
        settings.noSpeechThreshold = 0.6
        settings.vadThreshold = 0.1
        let sensitive = try await engine.transcribeSamples(quiet, settings: settings)
        settings.vadThreshold = 0.9
        let strict = try await engine.transcribeSamples(quiet, settings: settings)
        print("[VAD-THRESHOLD] sensitive=\(sensitive) strict=\(strict)")
        XCTAssertTrue(sensitive.lowercased().contains("fellow americans"), sensitive)
        XCTAssertFalse(strict.lowercased().contains("fellow americans"), strict)
        XCTAssertNotEqual(sensitive, strict)
        settings.vadThreshold = 0.1
        let silence = try await engine.transcribeSamples([Float](repeating: 0, count: 48_000), settings: settings)
        XCTAssertTrue(silence.isEmpty)
    }
}
