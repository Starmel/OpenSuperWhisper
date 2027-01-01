import XCTest
@testable import OpenSuperWhisper

private final class CountingEngine: TranscriptionEngine {
    var engineName: String { "Counting" }
    var isModelLoaded: Bool { true }
    var onProgressUpdate: ((Float) -> Void)?
    func initialize() async throws {}
    func transcribeAudio(url: URL, settings: Settings) async throws -> String { "text" }
    func cancelTranscription() {}
    func getSupportedLanguages() -> [String] { ["en"] }
}

private actor LoadCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

@MainActor
final class IdleUnloadTests: XCTestCase {
    private let selection = TranscriptionService.EngineSelection(engine: "counting", modelPath: nil, modelVersion: "v3")

    private func makeService(_ counter: LoadCounter) async throws -> TranscriptionService {
        let service = TranscriptionService(selection: selection, engineLoader: { _ in
            await counter.increment()
            return CountingEngine()
        })
        try await service.waitUntilReady()
        return service
    }

    func testIdleUnloadReleasesTheEngineAndTheNextUseLoadsItAgain() async throws {
        let counter = LoadCounter()
        let service = try await makeService(counter)
        XCTAssertTrue(service.isEngineLoaded)

        service.unloadIfIdle()
        XCTAssertFalse(service.isEngineLoaded)
        XCTAssertTrue(service.isUnloadedForIdle)
        XCTAssertFalse(service.isLoading)

        let text = try await service.transcribeAudio(url: URL(fileURLWithPath: "/unused.wav"), settings: Settings())
        XCTAssertEqual(text, "text")
        XCTAssertTrue(service.isEngineLoaded)
        XCTAssertFalse(service.isUnloadedForIdle)
        let loads = await counter.count
        XCTAssertEqual(loads, 2)
        await service.shutdown()
    }

    func testReloadAfterIdleDoesNotShowTheLoadingState() async throws {
        let counter = LoadCounter()
        let service = try await makeService(counter)
        service.unloadIfIdle()

        // Recording start is the trigger for the background reload.
        service.prepareForRecording()
        XCTAssertFalse(service.isLoading, "A reload after idle must not block the UI as 'loading'")
        try await service.waitUntilReady()
        XCTAssertTrue(service.isEngineLoaded)
        await service.shutdown()
    }

    func testCountdownUnloadsAfterTheInterval() async throws {
        let counter = LoadCounter()
        let service = try await makeService(counter)
        service.scheduleIdleUnload(after: 0.05)
        for _ in 0..<100 where service.isEngineLoaded {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(service.isEngineLoaded)
        await service.shutdown()
    }

    func testEngineStaysLoadedWhenTheSettingIsOff() async throws {
        let saved = AppPreferences.shared.modelUnloadAfterMinutes
        AppPreferences.shared.modelUnloadAfterMinutes = 0
        defer { AppPreferences.shared.modelUnloadAfterMinutes = saved }
        let counter = LoadCounter()
        let service = try await makeService(counter)
        service.scheduleIdleUnload()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(service.isEngineLoaded)
        await service.shutdown()
    }

    func testModelUnloadsAfterAnHourByDefault() {
        let key = "modelUnloadAfterMinutes"
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        XCTAssertEqual(AppPreferences.shared.modelUnloadAfterMinutes, 60)
        XCTAssertTrue(ModelMemorySettingsView.options.contains(60))
    }

    func testUnloadMenuLabels() {
        XCTAssertEqual(ModelMemorySettingsView.options.first, 0)
        XCTAssertEqual(ModelMemorySettingsView.label(for: 0), "Never")
        XCTAssertEqual(ModelMemorySettingsView.label(for: 1), "1 minute")
        XCTAssertEqual(ModelMemorySettingsView.label(for: 15), "15 minutes")
        XCTAssertEqual(ModelMemorySettingsView.label(for: 60), "1 hour")
    }
}

final class KeepAudioTests: XCTestCase {
    private func makeTempAudio() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("keep-audio-\(UUID()).wav")
        try Data([1, 2, 3]).write(to: url)
        return url
    }

    func testAudioIsMovedNextToHistoryWhenKept() throws {
        let temp = try makeTempAudio()
        let final = FileManager.default.temporaryDirectory
            .appendingPathComponent("keep-audio-store-\(UUID())/final.wav")
        defer { try? FileManager.default.removeItem(at: final.deletingLastPathComponent()) }

        try RecordingStore.storeTranscribedAudio(from: temp, to: final, keepAudio: true)

        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
        XCTAssertEqual(try Data(contentsOf: final), Data([1, 2, 3]))
    }

    func testAudioIsDeletedWhenNotKept() throws {
        let temp = try makeTempAudio()
        let final = FileManager.default.temporaryDirectory
            .appendingPathComponent("keep-audio-store-\(UUID())/final.wav")

        try RecordingStore.storeTranscribedAudio(from: temp, to: final, keepAudio: false)

        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: final.path))
    }

    func testRecordingWithoutAudioCannotBePlayedOrRegenerated() throws {
        let id = UUID()
        var recording = Recording(id: id, timestamp: Date(), fileName: Recording.fileName(for: id),
                                  transcription: "text", duration: 1, status: .completed, progress: 1, sourceFileURL: nil)
        XCTAssertFalse(recording.hasStoredAudio)
        XCTAssertFalse(recording.canRegenerate)

        // An imported file can still be transcribed again from its original.
        let source = try makeTempAudio()
        defer { try? FileManager.default.removeItem(at: source) }
        recording.sourceFileURL = source.path
        XCTAssertFalse(recording.hasStoredAudio)
        XCTAssertTrue(recording.canRegenerate)
    }
}

final class StrictHoldTests: XCTestCase {
    func testReleaseStopsOnlyAHeldPress() {
        XCTAssertTrue(ShortcutManager.shouldStopOnRelease(holdToRecord: true, holdMode: true, hasActiveIndicator: true))
        // A tap shorter than the threshold (default mode) keeps recording on.
        XCTAssertFalse(ShortcutManager.shouldStopOnRelease(holdToRecord: true, holdMode: false, hasActiveIndicator: true))
        XCTAssertFalse(ShortcutManager.shouldStopOnRelease(holdToRecord: true, holdMode: true, hasActiveIndicator: false))
        XCTAssertFalse(ShortcutManager.shouldStopOnRelease(holdToRecord: false, holdMode: true, hasActiveIndicator: true))
    }

    func testStrictModeIsOffByDefault() {
        let key = "strictHoldToRecord"
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        XCTAssertFalse(AppPreferences.shared.strictHoldToRecord)
    }
}
