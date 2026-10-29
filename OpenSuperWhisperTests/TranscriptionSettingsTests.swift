import XCTest
@testable import OpenSuperWhisper

final class WhisperTimestampSettingsTests: XCTestCase {
    func testInternalTimestampsStayEnabledForBothOutputFormats() {
        for showTimestamps in [false, true] {
            var settings = Settings()
            settings.showTimestamps = showTimestamps
            var params = WhisperEngine.makeFullParams(
                settings: settings, nThreads: 4, modelTextContext: 448, initialPromptTokenCount: 0
            )
            XCTAssertFalse(params.noTimestamps)
            XCTAssertFalse(params.toC().no_timestamps)
        }
    }

    func testSpeechTrimmingMapsLeadingAndInternalSilenceToOriginalTimes() {
        let samples = (0..<160_000).map(Float.init)
        let audio = WhisperEngine.speechOnlyAudio(from: samples, segments: [
            WhisperVadSegment(startCs: 200, endCs: 300),
            WhisperVadSegment(startCs: 700, endCs: 800),
        ])

        XCTAssertEqual(audio.samples, Array(samples[32_000..<49_600])
            + [Float](repeating: 0, count: 1_600) + Array(samples[112_000..<128_000]))
        XCTAssertEqual(audio.originalTimeRange(startCs: 0, endCs: 100), 200...300)
        XCTAssertEqual(audio.originalTimeRange(startCs: 0, endCs: 110), 200...300)
        XCTAssertEqual(audio.originalTimeRange(startCs: 110, endCs: 220), 700...800)
        XCTAssertEqual(audio.originalTimeRange(startCs: 115, endCs: 220), 700...800)
        XCTAssertEqual(audio.originalTimeRange(startCs: 120, endCs: 220), 700...800)
        XCTAssertEqual(audio.originalTimeRange(startCs: 105, endCs: 115), 700...700)
        XCTAssertEqual(audio.originalTimeRange(startCs: 50, endCs: 170), 250...750)
        XCTAssertEqual(audio.originalTimeRange(startCs: 0, endCs: 3_000), 200...800)
    }

    func testSpeechTrimmingClampsFileEdgesAndSkipsEmptySegments() {
        let samples = [Float](repeating: 1, count: 16_000)
        let audio = WhisperEngine.speechOnlyAudio(from: samples, segments: [
            WhisperVadSegment(startCs: 20, endCs: 20),
            WhisperVadSegment(startCs: -20, endCs: 150),
        ])
        XCTAssertEqual(audio.samples, samples)
        XCTAssertEqual(audio.originalTimeRange(startCs: -10, endCs: 50), 0...50)
        XCTAssertEqual(audio.originalTimeRange(startCs: 50, endCs: 150), 50...100)
    }

    func testSpeechTrimmingOfSilenceIsEmpty() {
        let audio = WhisperEngine.speechOnlyAudio(from: [Float](repeating: 0, count: 16_000), segments: [])
        XCTAssertTrue(audio.samples.isEmpty)
        XCTAssertTrue(audio.timeline.isEmpty)
    }
}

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
    func testDisplayedTimestampsKeepOriginalPauses() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let model = root.appendingPathComponent("ggml-tiny.en.bin")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: model.path), "tiny.en model not present")
        let engine = WhisperEngine(modelPath: model.path)
        try await engine.initialize()
        let converted = try await engine.convertAudioToPCM(fileURL: root.appendingPathComponent("jfk.wav"))
        let speech = try XCTUnwrap(converted)
        let padding = [Float](repeating: 0, count: 80_000)
        let input = padding + speech + [Float](repeating: 0, count: 320_000) + speech + padding
        var settings = Settings()
        settings.selectedLanguage = "en"
        settings.initialPrompt = ""
        settings.showTimestamps = true
        settings.useBeamSearch = false
        settings.temperature = 0
        settings.suppressBlankAudio = true
        settings.noSpeechThreshold = 0.6
        settings.vadThreshold = 0.5
        let text = try await engine.transcribeSamples(input, settings: settings)
        let expression = try NSRegularExpression(pattern: #"\[([0-9.]+)->([0-9.]+)\]"#)
        let timestamps = try expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            let start = try XCTUnwrap(Range(match.range(at: 1), in: text))
            let end = try XCTUnwrap(Range(match.range(at: 2), in: text))
            return (try XCTUnwrap(Double(text[start])), try XCTUnwrap(Double(text[end])))
        }
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(timestamps.first).0, 4.5, text)
        XCTAssertGreaterThan(try XCTUnwrap(timestamps.last).0, 35, text)
        XCTAssertGreaterThan(try XCTUnwrap(timestamps.last).1, 40, text)
        XCTAssertLessThanOrEqual(try XCTUnwrap(timestamps.last).1, Double(input.count) / 16_000 - 3, text)
        XCTAssertTrue(timestamps.allSatisfy { $0.0 <= $0.1 }, text)
        print("[VAD-TIMESTAMPS] \(text)")
    }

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
