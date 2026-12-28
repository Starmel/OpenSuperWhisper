import Foundation
import XCTest
@testable import OpenSuperWhisper

final class TinyASRTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    func testCatalog() throws {
        XCTAssertEqual(TinyCatalog.packs.count, 38)
        XCTAssertEqual(Set(TinyCatalog.shared.map(\.id)), ["silero_vad.onnx", "tinylid.bin", "tinypar.tpar"])
        XCTAssertEqual(Set(TinyCatalog.assets.map(\.id)).count, TinyCatalog.assets.count)
        for asset in TinyCatalog.assets {
            XCTAssertTrue(asset.bytes > 0 && asset.unpacked > 0)
            XCTAssertEqual(asset.sha256.count, 64)
            XCTAssertTrue(asset.url.path.contains(TinyCatalog.revision))
        }
        let pack = try XCTUnwrap(TinyCatalog.packs.first { $0.id == "en-ru-uk.tzf" })
        XCTAssertEqual(Set(TinyCatalog.languages([pack, pack])), ["auto", "en", "ru", "uk"])
        XCTAssertEqual(TinyCatalog.languages([]), ["auto"])
        XCTAssertNotEqual(TinyCatalog.name("zh-Hans"), TinyCatalog.name("zh-Hant"))
    }

    func testCorruptDownloadIsNeverInstalled() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = directory.appendingPathComponent("bad.gz")
        try Data([1, 2, 3]).write(to: archive)
        let asset = try XCTUnwrap(TinyCatalog.packs.first)
        XCTAssertThrowsError(try TinyInstaller.unpack(asset, archive: archive, directory: directory))
        XCTAssertFalse(asset.exists(in: directory))
    }

    private func engine() async throws -> TinyASREngine {
        let folder = root.appendingPathComponent(".build/tiny-test/models")
        if ProcessInfo.processInfo.environment["OSW_TEST_TINYASR"] == "1" {
            let pack = try XCTUnwrap(TinyCatalog.packs.first { $0.id == "en-ru-uk.tzf" })
            try await TinyInstaller.install(pack, in: folder) { _ in }
        }
        try XCTSkipUnless(FileManager.default.fileExists(atPath: folder.path), "Set TEST_RUNNER_OSW_TEST_TINYASR=1 to download test weights.")
        let engine = TinyASREngine(directory: folder)
        try await engine.initialize()
        return engine
    }

    func testLongFilesAutoDetectAndSilence() async throws {
        let engine = try await engine()
        var settings = Settings()
        settings.selectedLanguage = "auto"
        settings.initialPrompt = ""
        settings.showTimestamps = false
        settings.useBeamSearch = false
        let silence = try await engine.transcribeSamples(Array(repeating: 0, count: 32000), settings: settings)
        XCTAssertEqual(silence, "")
        for (code, anchor) in [("en", "silver"), ("ru", "серебряный")] {
            let file = root.appendingPathComponent("OpenSuperWhisperTests/Fixtures/long_\(code)")
            let text = try await engine.transcribeAudio(url: file.appendingPathExtension("m4a"), settings: settings)
            let reference = try String(contentsOf: file.appendingPathExtension("txt"), encoding: .utf8)
            let wer = WhisperTurboRegressionTests.wordErrorRate(reference: reference, transcription: text)
            print("tinyASR \(code) WER=\(wer)")
            XCTAssertLessThan(wer, 0.25, text)
            XCTAssertTrue(text.lowercased().contains(anchor), text)
        }
    }

    @MainActor
    func testPreparedAudioCancellationAndReuse() async throws {
        let engine = try await engine()
        let service = TranscriptionService(engine: engine)
        let pcm = try await engine.convertAudioToPCM(fileURL: root.appendingPathComponent("jfk.wav"))
        let samples = try XCTUnwrap(pcm)
        let missing = URL(fileURLWithPath: "/missing.wav")
        var settings = Settings()
        settings.selectedLanguage = "en"
        settings.initialPrompt = ""
        settings.showTimestamps = true
        let long = Array(repeating: samples, count: 20).flatMap { $0 }
        let task = Task { try await service.transcribeAudio(url: missing, settings: settings, pcmSamples: long) }
        while !service.isTranscribing { await Task.yield() }
        try await Task.sleep(nanoseconds: 50_000_000)
        service.cancelTranscription()
        do {
            _ = try await task.value
            XCTFail("Cancelled transcription returned a result")
        } catch is CancellationError {}
        XCTAssertTrue(service.transcribedText.isEmpty)
        let text = try await service.transcribeAudio(url: missing, settings: settings, pcmSamples: samples)
        XCTAssertTrue(text.contains("->") && text.lowercased().contains("country"), text)
        await service.shutdown()
    }
}
