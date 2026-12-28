import Foundation

/// One worker per loaded engine. The transcription service serializes requests.
/// Cancellation may arrive on another thread, including during pipe IO.
final class TinyASREngine: SampleTranscribing, PCMConverting, ReportingProgress {
    let engineName = "tinyASR"
    var onProgressUpdate: ((Float) -> Void)?
    private let directory: URL
    private let packs: [TinyAsset]
    private let lock = NSLock()
    private var worker: TinyWorker?
    private var cancelled = false
    private var isCancelled: Bool { lock.withLock { cancelled } }
    var isModelLoaded: Bool { lock.withLock { worker?.process.isRunning == true } }

    init(directory: URL = TinyCatalog.directory) {
        self.directory = directory
        packs = TinyCatalog.installed(in: directory)
    }

    func getSupportedLanguages() -> [String] { TinyCatalog.languages(packs) }

    func initialize() async throws {
        guard !packs.isEmpty else {
            throw TinyFailure("Download a tinyASR language pack in Settings → Model.")
        }
        try Task.checkCancellation()
        _ = try getWorker()
    }

    private func getWorker() throws -> TinyWorker {
        if let existing = lock.withLock({ worker }), existing.process.isRunning,
           existing.preferences == AppPreferences.shared.tinyVariants { return existing }
        let next = try TinyWorker(directory: directory, packs: packs)
        return try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            worker = next
            return next
        }
    }

    func cancelTranscription() {
        let old = lock.withLock {
            cancelled = true
            defer { worker = nil }
            return worker
        }
        old?.stop()
    }

    func transcribeAudio(url: URL, settings: Settings) async throws -> String {
        try await transcribe(settings) {
            guard let samples = try await self.convertAudioToPCM(fileURL: url, cancellationCheck: { self.isCancelled })
            else { throw TranscriptionError.audioConversionFailed }
            return samples
        }
    }

    func transcribeSamples(_ samples: [Float], settings: Settings) async throws -> String {
        try await transcribe(settings) { samples }
    }

    private func transcribe(_ settings: Settings, input: () async throws -> [Float]) async throws -> String {
        lock.withLock { cancelled = false }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let samples = try await input()
            guard !samples.isEmpty else { throw TranscriptionError.audioConversionFailed }
            try Task.checkCancellation()
            onProgressUpdate?(0.05)
            do {
                let current = try getWorker()
                let result = try current.recognize(samples, settings: settings) { [weak self] value in
                    self?.onProgressUpdate?(0.05 + 0.9 * value)
                }
                try Task.checkCancellation()
                guard !isCancelled else { throw CancellationError() }
                onProgressUpdate?(1)
                return result
            } catch {
                if isCancelled || Task.isCancelled { throw CancellationError() }
                lock.withLock { worker = nil }
                throw error
            }
        } onCancel: { self.cancelTranscription() }
    }
}

final class TinyWorker {
    let process = Process()
    let preferences = AppPreferences.shared.tinyVariants
    private let input = Pipe()
    private let output = Pipe()

    init(directory: URL, packs: [TinyAsset]) throws {
        process.executableURL = Bundle(for: TinyASREngine.self).bundleURL
            .appendingPathComponent("Contents/Helpers/osw-tinyasr")
        var cores: Int32 = 4
        var size = MemoryLayout.size(ofValue: cores)
        sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, nil, 0)
        let routes = packs.map { pack in
            let languages = pack.languages.sorted { a, b in
                preferences.contains(a) && !preferences.contains(b)
            }
            return pack.id + ":" + languages.joined(separator: ",")
        }
        // Larger pools cross CPU clusters and slow down short matrix operations.
        process.arguments = [directory.path, String(min(cores, 4))] + routes
        process.standardInput = input
        process.standardOutput = output
        // An interrupted write should report EPIPE, never terminate the app.
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw TinyFailure("Could not configure tinyASR input.")
        }
        try process.run()
        guard try response(progress: { _ in }) == "ready" else { throw TinyFailure("tinyASR failed to start.") }
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }

    deinit { stop() }

    // Framing is documented in TinyASR/src/main.rs. One request at a time.
    func begin(_ mode: String, settings: Settings) throws {
        let prompt = Data(settings.initialPrompt.utf8)
        let beam = settings.useBeamSearch ? max(1, min(10, settings.beamSize)) : 4
        let header = "\(settings.selectedLanguage) \(mode) \(beam) \(settings.showTimestamps ? 1 : 0) \(prompt.count)\n"
        let sink = input.fileHandleForWriting
        try sink.write(contentsOf: Data(header.utf8))
        try sink.write(contentsOf: prompt)
    }

    func stream(_ samples: [Float]) throws -> (language: String, committed: String, partial: String) {
        let sink = input.fileHandleForWriting
        var count = UInt32(samples.count).littleEndian
        try withUnsafeBytes(of: &count) { try sink.write(contentsOf: $0) }
        if !samples.isEmpty {
            try samples.withUnsafeBytes { try sink.write(contentsOf: $0) }
        }
        let fields = try response(progress: { _ in }).components(separatedBy: "\0")
        guard fields.count == 3 else { throw TinyFailure("Invalid live transcription.") }
        return (fields[0], fields[1], fields[2])
    }

    func recognize(_ samples: [Float], settings: Settings, progress: (Float) -> Void) throws -> String {
        try begin(String(samples.count), settings: settings)
        try samples.withUnsafeBytes { try input.fileHandleForWriting.write(contentsOf: $0) }
        let result = try response(progress: progress)
        guard let separator = result.firstIndex(of: "\n") else { throw TinyFailure("Invalid tinyASR result.") }
        let language = result[..<separator].prefix(2)
        let text = String(result[result.index(after: separator)...])
        if settings.useAsianAutocorrect, Settings.asianLanguages.contains(String(language)), !text.isEmpty {
            return AutocorrectWrapper.format(text)
        }
        return text
    }

    private func read(_ count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let part = try output.fileHandleForReading.read(upToCount: count - data.count), !part.isEmpty else {
                throw TinyFailure("tinyASR stopped unexpectedly. Check the installed language packs.")
            }
            data.append(part)
        }
        return data
    }

    private func response(progress: (Float) -> Void) throws -> String {
        while true {
            let code = try read(1)[0]
            if code < 100 { progress(Float(code) / 100); continue }
            let length = try read(4).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self)) }
            let message = try String(decoding: read(length), as: UTF8.self)
            guard code == 100 else { throw TinyFailure(message) }
            return message
        }
    }
}
