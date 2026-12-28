import Foundation
import AppKit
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
        XCTAssertEqual(TinyCatalog.pack(for: "ru", installed: [])?.id, pack.id)
        let other = try XCTUnwrap(TinyCatalog.packs.first { $0.id == "en-km.tzf" })
        XCTAssertEqual(TinyCatalog.pack(for: "en", installed: [other])?.id, other.id)
        XCTAssertNil(TinyCatalog.pack(for: "unknown", installed: [pack]))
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

    private func fixtureDirectory() async throws -> URL {
        let folder = root.appendingPathComponent(".build/tiny-test/models")
        if ProcessInfo.processInfo.environment["OSW_TEST_TINYASR"] == "1" {
            let pack = try XCTUnwrap(TinyCatalog.packs.first { $0.id == "en-ru-uk.tzf" })
            try await TinyInstaller.install(pack, in: folder) { _ in }
        }
        try XCTSkipUnless(FileManager.default.fileExists(atPath: folder.path), "Set TEST_RUNNER_OSW_TEST_TINYASR=1 to download test weights.")
        return folder
    }

    private func engine() async throws -> TinyASREngine {
        let engine = TinyASREngine(directory: try await fixtureDirectory())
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

    @MainActor
    func testLiveOutputAppendsOnlyFinalSuffixAndStopsOnLostFocus() {
        var received = ""
        var canInsert = true
        let output = TinyLiveOutput { text in
            guard canInsert else { return false }
            received += text
            return true
        }
        output.append("Привет")
        output.complete("Привет, мир!")
        output.complete("Привет, мир!")
        XCTAssertEqual(received, "Привет, мир!")
        canInsert = false
        output.append(" Lost focus")
        canInsert = true
        output.complete("Привет, мир! Lost focus")
        XCTAssertTrue(output.stopped)
        XCTAssertEqual(received, "Привет, мир!")
    }

    @MainActor
    func testTerminalPasteWithoutCaretCoalescesBurstsAndRestoresClipboard() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("original", forType: .string)
        var pasted = [String]()
        let delivery = DictationPasteboard(board: board) {
            pasted.append(board.string(forType: .string) ?? "")
        }
        let output = TinyLiveOutput(ready: { delivery.nextPaste == nil }) { text in
            delivery.insert(text)
            return true
        }
        output.append("Первая фраза.")
        output.append(" Вторая")
        output.append(" фраза.")
        XCTAssertEqual(pasted, ["Первая фраза."])
        output.complete("Первая фраза. Вторая фраза. Конец.")
        XCTAssertEqual(pasted, ["Первая фраза.", " Вторая фраза. Конец."])
        try await Task.sleep(for: .seconds(ClipboardUtil.clipboardRestoreDelay + 0.15))
        XCTAssertEqual(board.string(forType: .string), "original")
    }

    @MainActor
    func testShortDictationPastesOnceAndKeepsNewUserCopy() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var pasted = [String]()
        let delivery = DictationPasteboard(board: board) {
            pasted.append(board.string(forType: .string) ?? "")
        }
        let output = TinyLiveOutput { text in
            delivery.insert(text)
            return true
        }
        output.complete("Привет!")
        output.complete("Привет!")
        delivery.keepTranscript("Привет!")
        XCTAssertEqual(pasted, ["Привет!"])
        board.clearContents()
        board.setString("copied elsewhere", forType: .string)
        try await Task.sleep(for: .seconds(ClipboardUtil.clipboardRestoreDelay + 0.15))
        XCTAssertEqual(board.string(forType: .string), "copied elsewhere")
    }

    @MainActor
    func testLiveRecognitionBeforeStopAndNoDuplicateInsertion() async throws {
        let directory = try await fixtureDirectory()
        let engine = TinyASREngine(directory: directory)
        for mode in [TinyDictationMode.typing, .preview] {
            var settings = Settings()
            settings.selectedLanguage = mode == .typing ? "ru" : "auto"
            settings.initialPrompt = ""
            settings.showTimestamps = false
            settings.useBeamSearch = false
            let url = root.appendingPathComponent("OpenSuperWhisperTests/Fixtures/long_ru.m4a")
            let audio = try await engine.convertAudioToPCM(fileURL: url)
            let pcm = try XCTUnwrap(audio)
            XCTAssertGreaterThanOrEqual(pcm.count, 320000)
            guard pcm.count >= 320000 else { return }
            var seenPartial = false
            var received = ""
            let output = TinyLiveOutput { received += $0; return true }
            let stream = TinyLiveSession(mode: mode, settings: settings, directory: directory) { delta, partial in
                if !partial.isEmpty { seenPartial = true }
                if mode == .typing { output.append(delta) }
            }
            // Feed a complete sentence, with enough following speech for a commit.
            for index in stride(from: 0, to: 320000, by: 3200) {
                stream.push(Array(pcm[index..<(index + 3200)]))
            }
            for _ in 0..<1500 {
                if seenPartial && (mode == .preview || !received.isEmpty) { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(seenPartial)
            XCTAssertEqual(received.isEmpty, mode == .preview)
            let result = try await stream.finish()
            XCTAssertTrue(result.lowercased().contains("сегодня"), result)
            if mode == .typing {
                output.complete(result)
                XCTAssertEqual(received, result)
            }
        }
    }

    func testLiveSilenceAndCancellation() async throws {
        let directory = try await fixtureDirectory()
        var settings = Settings()
        settings.selectedLanguage = "auto"
        let stream = TinyLiveSession(mode: .preview, settings: settings, directory: directory) { _, _ in
            XCTFail("Silence produced text")
        }
        stream.push(Array(repeating: 0, count: 16000))
        let result = try await stream.finish()
        XCTAssertTrue(result.isEmpty)
        let cancelled = TinyLiveSession(mode: .typing, settings: settings, directory: directory) { _, _ in
            XCTFail("Late result")
        }
        cancelled.cancel()
        do {
            _ = try await cancelled.finish()
            XCTFail("Cancelled stream completed")
        } catch { XCTAssertTrue(error is CancellationError) }
    }
}
