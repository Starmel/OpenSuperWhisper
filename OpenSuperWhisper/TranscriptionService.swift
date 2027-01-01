import Foundation

@MainActor
class TranscriptionService: ObservableObject {
    /// Under XCTest the app is only a host process: it must not load the
    /// user's model. XCTest ends the host with exit() and never asks the app
    /// to terminate, so shutdown() is skipped and ggml's Metal teardown aborts
    /// on the still-loaded model — a crash report for every test host. Tests
    /// that need an engine create their own service or engine.
    static let shared: TranscriptionService = {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return TranscriptionService(deferEngineLoading: ())
        }
        return TranscriptionService()
    }()
    
    @Published private(set) var isTranscribing = false
    @Published private(set) var transcribedText = ""
    @Published private(set) var currentSegment = ""
    @Published private(set) var isLoading = false
    @Published private(set) var progress: Float = 0.0
    @Published private(set) var isConverting = false
    @Published private(set) var conversionProgress: Float = 0.0
    
    private final class TranscriptionTaskBox {
        let id: UUID
        let engine: TranscriptionEngine
        let task: Task<String, Error>

        init(id: UUID, engine: TranscriptionEngine, task: Task<String, Error>) {
            self.id = id
            self.engine = engine
            self.task = task
        }
    }
    
    private var currentEngine: TranscriptionEngine?
    private var transcriptionTask: TranscriptionTaskBox? = nil
    var activeOperationID: UUID? { transcriptionTask?.id }
    private var cancellationRequestedFor: UUID?

    private struct RecordingPreparation {
        let engine: WhisperEngine
        let task: Task<Void, Error>
    }

    private var recordingPreparation: RecordingPreparation?
    private var backgroundOperations: [UUID: Task<Void, Never>] = [:]
    private var shutdownTask: Task<Void, Never>?
    private var shutdownEngines: [WhisperEngine] = []
    private(set) var isShuttingDown = false

    func shutdown() async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        isShuttingDown = true
        idleUnloadTask?.cancel()
        engineLoadTask?.cancel()
        cancelTranscription()
        let engine = currentEngine
        let preparation = recordingPreparation
        let activeTask = transcriptionTask
        let operations = Array(backgroundOperations.values)
        let task = Task {
            _ = await activeTask?.task.result
            _ = await preparation?.task.result
            for operation in operations {
                await operation.value
            }
            for engine in shutdownEngines {
                engine.unload()
            }
            shutdownEngines.removeAll()
            (activeTask?.engine as? WhisperEngine)?.unload()
            preparation?.engine.unload()
            (engine as? WhisperEngine)?.unload()
            currentEngine = nil
            recordingPreparation = nil
            transcriptionTask = nil
            engineLoadTask = nil
            engineLoadID = nil
            isLoading = false
            isTranscribing = false
        }
        shutdownTask = task
        await task.value
    }

    // MARK: - Idle unload

    private var idleUnloadTask: Task<Void, Never>?
    /// Set by an idle unload: the engine is gone on purpose and is loaded
    /// again on demand, without the "loading model" UI.
    private(set) var isUnloadedForIdle = false
    var isEngineLoaded: Bool { currentEngine != nil }

    /// (Re)starts the idle countdown. Called whenever the engine was just
    /// used or loaded, and when the setting changes.
    func scheduleIdleUnload(after interval: TimeInterval? = nil) {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        let seconds = interval ?? TimeInterval(AppPreferences.shared.modelUnloadAfterMinutes) * 60
        guard seconds > 0, !isShuttingDown else { return }
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.unloadIfIdle(retryAfter: seconds)
        }
    }

    /// Releases the model unless something is using it; in that case the
    /// countdown starts over.
    func unloadIfIdle(retryAfter: TimeInterval? = nil) {
        guard !isShuttingDown, currentEngine != nil else { return }
        guard transcriptionTask == nil, engineLoadTask == nil,
              !RecordingSessionController.shared.hasSession else {
            scheduleIdleUnload(after: retryAfter)
            return
        }
        (currentEngine as? WhisperEngine)?.unload()
        currentEngine = nil
        recordingPreparation = nil
        isUnloadedForIdle = true
    }

    /// Starts loading again after an idle unload. `isLoading` stays false:
    /// this is a background reload, not a state the UI should block on.
    private func reloadAfterIdleIfNeeded() {
        guard isUnloadedForIdle, currentEngine == nil, engineLoadTask == nil, !isShuttingDown else { return }
        loadEngine(selection: engineSelection ?? .current, silent: true)
    }

    func prepareForRecording() {
        // Recording has started: use the time the user speaks to reload.
        reloadAfterIdleIfNeeded()
        guard !isShuttingDown, !isLoading, transcriptionTask == nil, recordingPreparation == nil,
              let engine = currentEngine as? WhisperEngine else { return }
        let task = Task.detached(priority: .userInitiated) {
            try engine.prepareForRecording()
        }
        recordingPreparation = RecordingPreparation(engine: engine, task: task)
        let id = UUID()
        backgroundOperations[id] = Task { [weak self] in
            _ = await task.result
            self?.backgroundOperations[id] = nil
        }
    }
    
    struct EngineSelection: Equatable {
        let engine: String
        let modelPath: String?
        let modelVersion: String

        static var current: Self {
            let prefs = AppPreferences.shared
            if prefs.selectedEngine == "tinyasr" {
                return Self(engine: "tinyasr", modelPath: nil,
                            modelVersion: TinyCatalog.installed().map(\.id).joined(separator: ","))
            }
            return Self(engine: prefs.selectedEngine,
                        modelPath: prefs.selectedWhisperModelPath ?? prefs.selectedModelPath,
                        modelVersion: prefs.fluidAudioModelVersion)
        }
    }

    @Published private(set) var loadingError: String?
    private let engineLoader: (EngineSelection) async throws -> TranscriptionEngine
    private var engineLoadTask: Task<TranscriptionEngine, Error>?
    private var engineLoadID: UUID?
    private var engineSelection: EngineSelection?

    init(selection: EngineSelection = .current, engineLoader: @escaping (EngineSelection) async throws -> TranscriptionEngine = TranscriptionService.makeEngine) {
        self.engineLoader = engineLoader
        loadEngine(selection: selection)
    }

    private init(deferEngineLoading: Void) {
        engineLoader = Self.makeEngine
    }

    init(engine: TranscriptionEngine) {
        engineLoader = Self.makeEngine
        currentEngine = engine
    }

    private static func makeEngine(_ selection: EngineSelection) async throws -> TranscriptionEngine {
        let engine: TranscriptionEngine
        if selection.engine == "tinyasr" {
            engine = TinyASREngine()
        } else if selection.engine == "fluidaudio" {
            engine = FluidAudioEngine(modelVersion: selection.modelVersion)
        } else {
            guard let path = selection.modelPath, FileManager.default.fileExists(atPath: path) else {
                throw TranscriptionError.modelNotInstalled("Whisper")
            }
            engine = WhisperEngine(modelPath: path)
        }
        try await engine.initialize()
        return engine
    }

    func cancelTranscription() {
        guard let activeTask = transcriptionTask else { return }

        cancel(activeTask)
    }

    func cancelTranscription(operationID: UUID) {
        guard let activeTask = transcriptionTask,
              activeTask.id == operationID else { return }

        cancel(activeTask)
    }

    private func cancel(_ activeTask: TranscriptionTaskBox) {

        // Keep the task registered, and keep isTranscribing true, until the
        // engine's native call has actually returned. Clearing either here lets
        // a new recording enter the same engine while whisper.cpp is aborting.
        cancellationRequestedFor = activeTask.id
        activeTask.engine.cancelTranscription()
        activeTask.task.cancel()

        currentSegment = ""
        transcribedText = ""
        progress = 0.0
    }
    
    func loadEngine(selection: EngineSelection, silent: Bool = false) {
        guard !isShuttingDown else { return }
        guard selection != engineSelection || (engineLoadTask == nil && currentEngine == nil) else { return }
        engineLoadTask?.cancel()
        engineSelection = selection
        let id = UUID()
        engineLoadID = id
        currentEngine = nil
        recordingPreparation = nil
        loadingError = nil
        isLoading = !silent
        isUnloadedForIdle = false
        let loader = engineLoader
        let task = Task.detached(priority: .userInitiated) {
            let engine = try await loader(selection)
            try Task.checkCancellation()
            return engine
        }
        engineLoadTask = task
        backgroundOperations[id] = Task { [weak self] in
            let result = await task.result
            self?.finishEngineLoad(id: id, result: result)
            self?.backgroundOperations[id] = nil
        }
    }

    private func finishEngineLoad(id: UUID, result: Result<TranscriptionEngine, Error>) {
        guard !isShuttingDown else {
            if case .success(let engine as WhisperEngine) = result {
                shutdownEngines.append(engine)
            }
            return
        }
        guard engineLoadID == id else { return }
        engineLoadTask = nil
        engineLoadID = nil
        isLoading = false
        switch result {
        case .success(let engine):
            currentEngine = engine
            scheduleIdleUnload()
        case .failure(let error): loadingError = error.localizedDescription
        }
    }

    func waitUntilReady() async throws {
        guard !isShuttingDown else { throw CancellationError() }
        reloadAfterIdleIfNeeded()
        while let task = engineLoadTask, let id = engineLoadID {
            let result = await task.result
            try Task.checkCancellation()
            guard !isShuttingDown else { throw CancellationError() }
            finishEngineLoad(id: id, result: result)
        }
        try Task.checkCancellation()
        guard !isShuttingDown else { throw CancellationError() }
        guard currentEngine != nil else { throw TranscriptionError.contextInitializationFailed }
    }

    /// Forgets the loaded model after its files were deleted.
    func unloadEngine() {
        guard !isShuttingDown, transcriptionTask == nil,
              !RecordingSessionController.shared.hasSession else { return }
        idleUnloadTask?.cancel()
        engineLoadTask?.cancel()
        engineLoadTask = nil
        engineLoadID = nil
        engineSelection = nil
        (currentEngine as? WhisperEngine)?.unload()
        currentEngine = nil
        recordingPreparation = nil
        isLoading = false
        isUnloadedForIdle = false
    }

    func reloadEngine() {
        loadEngine(selection: .current)
    }

    func reloadModel(with path: String) {
        if AppPreferences.shared.selectedEngine == "whisper" {
            AppPreferences.shared.selectedWhisperModelPath = path
            reloadEngine()
        }
    }
    
    func transcribeAudio(url: URL, settings: Settings, pcmSamples: [Float]? = nil) async throws -> String {
        try await transcribeAudio(
            url: url,
            settings: settings,
            operationID: UUID(),
            pcmSamples: pcmSamples
        )
    }

    func transcribeAudio(
        url: URL,
        settings: Settings,
        operationID: UUID,
        pcmSamples: [Float]? = nil
    ) async throws -> String {
        try Task.checkCancellation()

        // Serialize access to the engine: a whisper context must not process
        // two transcriptions concurrently (indicator flow and queue flow can
        // both reach this point due to async busy checks).
        while true {
            try await waitUntilReady()
            guard let existing = transcriptionTask else { break }
            _ = try? await existing.task.value
            try Task.checkCancellation()
            if transcriptionTask === existing {
                transcriptionTask = nil
                if cancellationRequestedFor == existing.id {
                    cancellationRequestedFor = nil
                }
            }
        }
        
        progress = 0.0
        conversionProgress = 0.0
        isConverting = true
        isTranscribing = true
        transcribedText = ""
        currentSegment = ""
        cancellationRequestedFor = nil
        
        guard let engine = currentEngine else {
            isTranscribing = false
            isConverting = false
            throw TranscriptionError.contextInitializationFailed
        }

        let preparation = recordingPreparation
        recordingPreparation = nil

        // Setup progress callback for engines
        if let reportingEngine = engine as? ReportingProgress {
            reportingEngine.onProgressUpdate = { [weak self] newProgress in
                Task { @MainActor in
                    guard let self,
                          self.transcriptionTask?.id == operationID,
                          self.cancellationRequestedFor != operationID else { return }
                    self.progress = newProgress
                }
            }
        }
        
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            if let preparation, preparation.engine === engine {
                try await preparation.task.value
            }
            try Task.checkCancellation()
            
            let cancelled = await MainActor.run {
                guard let self = self else { return true }
                return self.cancellationRequestedFor == operationID
            }
            
            guard !cancelled else {
                throw CancellationError()
            }
            
            let result: String
            do {
                if let pcmSamples, let sampleEngine = engine as? SampleTranscribing {
                    result = try await sampleEngine.transcribeSamples(pcmSamples, settings: settings)
                } else {
                    result = try await engine.transcribeAudio(url: url, settings: settings)
                }
            } catch {
                // Native engines may surface their own generic error after an
                // abort callback. Preserve cancellation as cancellation for the
                // indicator and queue instead of treating it as a failed decode.
                try Task.checkCancellation()
                let cancellationRequested = await MainActor.run {
                    guard let self = self else { return true }
                    return self.cancellationRequestedFor == operationID
                }
                if cancellationRequested {
                    throw CancellationError()
                }
                throw error
            }
            
            try Task.checkCancellation()
            
            let finalCancelled = await MainActor.run {
                guard let self = self else { return true }
                return self.cancellationRequestedFor == operationID
                    || self.transcriptionTask?.id != operationID
            }

            guard !finalCancelled else {
                throw CancellationError()
            }

            let didPublish = await MainActor.run {
                guard let self,
                      self.transcriptionTask?.id == operationID,
                      self.cancellationRequestedFor != operationID else { return false }
                self.transcribedText = result
                self.progress = 1.0
                return true
            }

            guard didPublish else { throw CancellationError() }
            try Task.checkCancellation()
            
            return result
        }
        
        let taskBox = TranscriptionTaskBox(
            id: operationID,
            engine: engine,
            task: task
        )
        transcriptionTask = taskBox

        defer {
            if transcriptionTask === taskBox {
                let wasCancelled = cancellationRequestedFor == taskBox.id
                transcriptionTask = nil
                if wasCancelled {
                    cancellationRequestedFor = nil
                    transcribedText = ""
                }
                isTranscribing = false
                isConverting = false
                currentSegment = ""
                progress = wasCancelled ? 0.0 : 1.0
                scheduleIdleUnload()
            }
        }
        
        do {
            return try await task.value
        } catch is CancellationError {
            throw CancellationError()
        }
    }
}

enum TranscriptionError: LocalizedError, Equatable {
    /// The engine's name.
    case modelNotInstalled(String)
    case contextInitializationFailed
    case audioConversionFailed
    case processingFailed

    var errorDescription: String? {
        switch self {
        case .modelNotInstalled(let engine):
            return "No \(engine) model is installed. Download one in Settings → Model."
        case .contextInitializationFailed:
            return "The speech model is not loaded. Select or download a model in Settings → Model."
        case .audioConversionFailed: return "The audio could not be read."
        case .processingFailed: return "The speech could not be transcribed."
        }
    }
}
