import Cocoa
import Combine
import SwiftUI

enum RecordingState {
    case idle
    case connecting
    case recording
    case decoding
    case busy
    case noMicrophone
}

@MainActor
protocol IndicatorViewDelegate: AnyObject {
    
    @discardableResult
    func didFinishDecoding(from viewModel: IndicatorViewModel) -> Bool
}

@MainActor
class IndicatorViewModel: ObservableObject {
    static let cancelConfirmationThreshold: TimeInterval = 10.0
    static let cancelConfirmationWindow: TimeInterval = 5.0
    
    @Published var state: RecordingState = .idle
    @Published var isBlinking = false
    @Published var isConfirmingCancel = false
    @Published var recorder: AudioRecorder = .shared
    let mode = TinyDictationMode.current
    @Published var liveText = ""
    /// Recognized text is not reaching the editor (focus moved, no usable
    /// target); it is still saved to history.
    @Published var isLiveOutputPaused = false
    private var live: TinyLiveSession?
    private var target: TinyTypingTarget?
    private var output: TinyLiveOutput?
    private var livePasteboard: DictationPasteboard?
    private var committed = ""

    private func beginLive(_ id: UUID) {
        guard mode != .standard else { return }
        live = TinyLiveSession(mode: mode) { [weak self] delta, partial in
            guard let self, self.recordingSessionID == id, self.live != nil else { return }
            self.committed = String((self.committed + delta).suffix(160))
            self.output?.append(delta)
            if self.output?.stopped == true { self.isLiveOutputPaused = true }
            self.liveText = String((self.committed + " " + partial).suffix(180))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    // Resolve the AX target only after capture is queued. A slow editor must
    // not make the microphone lose the start of the first word.
    private func configureLiveOutput() {
        guard live != nil else { return }
        if AppPreferences.shared.autoPasteTranscription {
            target = TinyTypingTarget()
            if mode == .typing, let target {
                let board = DictationPasteboard()
                livePasteboard = board
                output = TinyLiveOutput(ready: { (board.nextPaste ?? .now) <= .now }) { text in
                    guard target.isCurrent, AppPreferences.shared.autoPasteTranscription else { return false }
                    board.insert(text)
                    target.didPaste(text)
                    return true
                }
            }
        }
        isLiveOutputPaused = target == nil && AppPreferences.shared.autoPasteTranscription
    }

    private func endLive() {
        live?.cancel()
        live = nil
        target = nil
        output = nil
        livePasteboard = nil
        committed = ""
        liveText = ""
        isLiveOutputPaused = false
    }

    private func deliver(_ text: String) async throws {
        guard live != nil else { insertText(text); return }
        let prefs = AppPreferences.shared
        let final = Self.applyPostProcessing(text)
        if let output, let livePasteboard {
            if let next = livePasteboard.nextPaste, next > .now {
                try await Task.sleep(until: next, clock: .continuous)
            }
            try Task.checkCancellation()
            output.complete(final)
            if prefs.autoCopyToClipboard {
                if output.inserted.isEmpty { ClipboardUtil.copyToClipboard(final) }
                else { livePasteboard.keepTranscript(final) }
            }
        } else if target?.isCurrent == true {
            insertText(text)
        } else if prefs.autoCopyToClipboard {
            ClipboardUtil.copyToClipboard(final)
        }
    }
    
    var recordingStartedAt: Date?
    
    var delegate: IndicatorViewDelegate?
    private var blinkTimer: Timer?
    private var hideTimer: Timer?
    private var confirmCancelTimer: Timer?
    private var decodingTask: Task<Void, Never>?
    private var decodingSessionID: UUID?
    private var recordingSessionID: UUID?
    private var cancellables = Set<AnyCancellable>()
    
    private let recordingStore: RecordingStore
    private let transcriptionService: TranscriptionService
    private let transcriptionQueue: TranscriptionQueue
    private let stopRecordingOperation: () async -> RecordedAudio?
    private let cancelAudioRecordingOperation: () -> Void
    
    init(
        transcriptionService: TranscriptionService = .shared,
        recordingStore: RecordingStore = .shared,
        stopRecording: @escaping () async -> RecordedAudio? = {
            await AudioRecorder.shared.stopRecording()
        },
        cancelAudioRecording: @escaping () -> Void = {
            AudioRecorder.shared.cancelRecording()
        }
    ) {
        self.recordingStore = recordingStore
        self.transcriptionService = transcriptionService
        self.transcriptionQueue = TranscriptionQueue.shared
        self.stopRecordingOperation = stopRecording
        self.cancelAudioRecordingOperation = cancelAudioRecording
        
        recorder.$startFailure
            .compactMap { $0 }
            .sink { [weak self] failure in
                guard let self, self.recordingSessionID == failure.sessionID else { return }
                self.resetAfterRecordingFailure()
                if failure.needsMicrophoneAccess {
                    AppErrorCenter.shared.reportMicrophoneAccessNeeded()
                } else {
                    AppErrorCenter.shared.report("Recording failed", message: failure.message)
                }
            }
            .store(in: &cancellables)

        recorder.$isConnecting
            .receive(on: RunLoop.main)
            .sink { [weak self] isConnecting in
                guard let self, let id = self.recordingSessionID,
                      RecordingSessionController.shared.currentID == id,
                      RecordingSessionController.shared.isCapturing else { return }
                if isConnecting && self.recorder.isConnecting {
                    self.state = .connecting
                    self.stopBlinking()
                }
            }
            .store(in: &cancellables)
        
        recorder.$isRecording
            .receive(on: RunLoop.main)
            .sink { [weak self] isRecording in
                guard let self, let id = self.recordingSessionID,
                      RecordingSessionController.shared.currentID == id,
                      RecordingSessionController.shared.isCapturing else { return }
                if isRecording && self.recorder.isRecording {
                    self.state = .recording
                    self.startBlinking()
                }
            }
            .store(in: &cancellables)
    }
    
    var isTranscriptionBusy: Bool {
        transcriptionService.isLoading || transcriptionService.isTranscribing || transcriptionQueue.isProcessing
    }
    
    func showBusyMessage() {
        showAutoDismissingMessage(.busy)
    }

    private func showAutoDismissingMessage(_ message: RecordingState) {
        state = message

        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                _ = self.delegate?.didFinishDecoding(from: self)
            }
        }
    }

    func resetAfterRecordingFailure() {
        endLive()
        RecordingSessionController.shared.finish(recordingSessionID)
        recordingSessionID = nil
        state = .idle
        stopBlinking()
        recordingStartedAt = nil
        resetCancelConfirmation()
        _ = delegate?.didFinishDecoding(from: self)
    }

    /// `playStartSound: false` starts capturing silently; the caller plays the
    /// sound later, once it knows the press was intentional.
    func startRecording(playStartSound: Bool = true) {
        // getActiveMicrophone() only reads the cached currentMicrophone, so
        // this guard costs no CoreAudio HAL round-trip on the main thread.
        // Checked first: "busy" would be a misleading answer when recording
        // is impossible anyway.
        guard MicrophoneService.shared.getActiveMicrophone() != nil else {
            showAutoDismissingMessage(.noMicrophone)
            return
        }

        if isTranscriptionBusy {
            showBusyMessage()
            return
        }

        // Optimistically assume recording: querying the microphone here costs
        // CoreAudio HAL round-trips on the main thread right before the appear
        // animation. The recorder resolves the real state on its own queue and
        // publishes isConnecting/isRecording, which the sinks above translate
        // into .connecting/.recording.
        guard let id = RecordingSessionController.shared.begin(stop: { self.decodeRecording() }) else { return }
        recordingSessionID = id
        state = .recording
        startBlinking()
        recordingStartedAt = Date()
        
        beginLive(id)
        recorder.startRecording(sessionID: id, playSound: playStartSound, onSamples: live?.push)
        configureLiveOutput()
    }
    
    func handleCancelRequest() -> Bool {
        guard state == .recording,
              !AppPreferences.shared.escCancelWithoutConfirmation,
              !isConfirmingCancel,
              let startedAt = recordingStartedAt,
              Date().timeIntervalSince(startedAt) >= Self.cancelConfirmationThreshold
        else {
            return true
        }
        
        isConfirmingCancel = true
        confirmCancelTimer?.invalidate()
        confirmCancelTimer = Timer.scheduledTimer(withTimeInterval: Self.cancelConfirmationWindow, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.resetCancelConfirmation()
            }
        }
        return false
    }
    
    private func resetCancelConfirmation() {
        confirmCancelTimer?.invalidate()
        confirmCancelTimer = nil
        isConfirmingCancel = false
    }
    
    func startDecoding() {
        if RecordingSessionController.shared.hasSession {
            RecordingSessionController.shared.requestStop()
        } else {
            decodeRecording()
        }
    }

    private func decodeRecording() {
        // A second stop request (double hotkey press, hold-mode key-up) must not
        // restart decoding or hide the window while transcription is in flight.
        guard state == .recording || state == .connecting else { return }
        
        resetCancelConfirmation()
        stopBlinking()
        
        if live == nil && isTranscriptionBusy {
            // The engine is busy with another transcription: keep the user's audio
            // and put it into the queue instead of deleting it.
            Task { [weak self] in
                guard let self = self else { return }
                defer {
                    RecordingSessionController.shared.finish(self.recordingSessionID)
                    self.recordingSessionID = nil
                }
                if let audio = await self.stopRecordingOperation() {
                    await self.transcriptionQueue.addFileToQueue(url: audio.url)
                }
            }
            showBusyMessage()
            return
        }
        
        state = .decoding

        let sessionID = UUID()
        decodingSessionID = sessionID
        decodingTask = Task { [weak self] in
            guard let self = self else { return }

            guard let audio = await self.stopRecordingOperation() else {
                print("!!! Not found record url !!!")
                self.finishDecoding(sessionID: sessionID)
                return
            }
            let tempURL = audio.url
            var savedRecording: Recording?

            do {
                try Task.checkCancellation()
                guard self.decodingSessionID == sessionID else {
                    throw CancellationError()
                }

                print("start decoding...")
                let duration = audio.duration
                try Task.checkCancellation()
                guard self.decodingSessionID == sessionID else {
                    throw CancellationError()
                }

                let text: String
                if let live {
                    do {
                        text = try await live.finish()
                    } catch {
                        try Task.checkCancellation()
                        // The original recording is intact. Retry offline, but never
                        // re-paste a different transcript over already committed text.
                        text = try await transcriptionService.transcribeAudio(
                            url: tempURL, settings: Settings(), operationID: sessionID, pcmSamples: audio.samples)
                    }
                } else {
                    text = try await transcriptionService.transcribeAudio(
                        url: tempURL, settings: Settings(), operationID: sessionID, pcmSamples: audio.samples)
                }
                try Task.checkCancellation()
                guard self.decodingSessionID == sessionID else {
                    throw CancellationError()
                }

                if text.isEmpty {
                    try? FileManager.default.removeItem(at: tempURL)
                    print("No speech detected, dictation discarded")
                } else {
                    let timestamp = Date()
                    let recordingId = UUID()
                    let fileName = Recording.fileName(for: recordingId)
                    let newRecording = Recording(
                        id: recordingId,
                        timestamp: timestamp,
                        fileName: fileName,
                        transcription: text,
                        duration: duration,
                        status: .completed,
                        progress: 1.0,
                        sourceFileURL: nil
                    )

                    try RecordingStore.storeTranscribedAudio(from: tempURL, to: newRecording.url)
                    savedRecording = newRecording
                    do { try await self.recordingStore.addRecordingSync(newRecording) }
                    catch { throw PreservedAudioError(url: newRecording.url, underlying: error) }

                    try Task.checkCancellation()
                    guard self.decodingSessionID == sessionID else { throw CancellationError() }
                    try await deliver(text)
                    print("Transcription result: \(text)")
                }
            } catch is CancellationError {
                if let savedRecording {
                    do { try await Task { try await recordingStore.deleteRecordingSync(savedRecording, cancelTranscription: false) }.value }
                    catch { AppErrorCenter.shared.report("Cancelled recording could not be removed", error: error) }
                } else {
                    try? FileManager.default.removeItem(at: tempURL)
                }
                print("Transcription cancelled")
            } catch {
                if Task.isCancelled || self.decodingSessionID != sessionID {
                    if let savedRecording {
                        do { try await Task { try await recordingStore.deleteRecordingSync(savedRecording, cancelTranscription: false) }.value }
                        catch { AppErrorCenter.shared.report("Cancelled recording could not be removed", error: error) }
                    } else {
                        try? FileManager.default.removeItem(at: tempURL)
                    }
                    print("Transcription cancelled")
                } else {
                    let source = (error as? PreservedAudioError)?.url ?? audio.url
                    await self.recordingStore.preserveFailedDictation(RecordedAudio(url: source, samples: audio.samples), error: error)
                }
            }

            self.finishDecoding(sessionID: sessionID)
        }
    }

    private func finishDecoding(sessionID: UUID) {
        guard decodingSessionID == sessionID else { return }
        endLive()
        decodingSessionID = nil
        decodingTask = nil
        RecordingSessionController.shared.finish(recordingSessionID)
        recordingSessionID = nil
        _ = delegate?.didFinishDecoding(from: self)
    }
    
    func insertText(_ text: String) {
        guard !text.isEmpty else { return }
        let finalText = Self.applyPostProcessing(text)
        let prefs = AppPreferences.shared

        if prefs.autoPasteTranscription {
            if prefs.autoCopyToClipboard {
                // Paste and keep in clipboard
                ClipboardUtil.insertTextAndKeepInClipboard(finalText)
            } else {
                // Paste but restore original clipboard (legacy behavior)
                ClipboardUtil.insertText(finalText)
            }
        } else if prefs.autoCopyToClipboard {
            // Only copy to clipboard, don't paste
            ClipboardUtil.copyToClipboard(finalText)
        }
        // If both are false, do nothing

    }
    
    static func applyPostProcessing(_ text: String) -> String {
        guard AppPreferences.shared.addSpaceAfterSentence,
              let lastChar = text.last,
              lastChar.isPunctuation else {
            return text
        }
        return text + " "
    }
    
    private func startBlinking() {
        blinkTimer?.invalidate()
        blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            // Update UI on the main thread
            Task { @MainActor in
                guard let self = self else { return }
                self.isBlinking.toggle()
            }
        }
    }
    
    private func stopBlinking() {
        blinkTimer?.invalidate()
        blinkTimer = nil
        isBlinking = false
    }

    func cleanup() {
        endLive()
        stopBlinking()
        resetCancelConfirmation()
        recordingStartedAt = nil
        hideTimer?.invalidate()
        hideTimer = nil
        cancellables.removeAll()
    }

    func cancelRecording() {
        endLive()
        hideTimer?.invalidate()
        hideTimer = nil

        if state == .decoding {
            // In decoding the recorder is already stopped. Cancel both the
            // Swift task and the native engine operation, and invalidate the
            // session before either can save or paste a late result.
            let cancelledSessionID = decodingSessionID
            decodingSessionID = nil
            decodingTask?.cancel()
            decodingTask = nil
            if let cancelledSessionID {
                transcriptionService.cancelTranscription(
                    operationID: cancelledSessionID
                )
            }
        }

        if state != .decoding {
            cancelAudioRecordingOperation()
        }
        RecordingSessionController.shared.finish(recordingSessionID)
        recordingSessionID = nil
    }
}

struct RecordingIndicator: View {
    let isBlinking: Bool
    
    var body: some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [
                        Color.red.opacity(0.8),
                        Color.red
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .frame(width: 8, height: 8)
            .shadow(color: .red.opacity(0.5), radius: 4)
            .opacity(isBlinking ? 0.3 : 1.0)
            .animation(.easeInOut(duration: 0.4), value: isBlinking)
    }
}

struct CancelConfirmationBar: View {
    @State private var progress: CGFloat = 1
    
    var body: some View {
        GeometryReader { geo in
            Capsule()
                .fill(Color.orange)
                .frame(width: geo.size.width * progress, height: 2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 2)
        .padding(.horizontal, 12)
        .padding(.bottom, 3)
        .onAppear {
            withAnimation(.linear(duration: IndicatorViewModel.cancelConfirmationWindow)) {
                progress = 0
            }
        }
    }
}

struct IndicatorWindow: View {
    /// Geometry shared with IndicatorWindowManager. The panel must be larger
    /// than the card: everything drawn outside the window bounds is cut off,
    /// so the appear offset (moves the card down) and the spring overshoot
    /// need margins, otherwise the card edges are visibly clipped mid-animation.
    static let cardSize = CGSize(width: 200, height: 36)
    static let windowSize = CGSize(width: 256, height: 96)
    static let horizontalPadding: CGFloat = 24
    static let iconWidth: CGFloat = 24
    static let iconSpacing: CGFloat = 8
    static let textWidth = cardSize.width - 2 * horizontalPadding - iconWidth - iconSpacing

    /// The last whole words of `text` that fit on the card's single line. A last
    /// word that is too long on its own (or a script without spaces) is returned
    /// as is; the label then truncates its beginning.
    static func lastWords(of text: String, fitting width: CGFloat = textWidth) -> String {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        var result = ""
        for word in text.split(whereSeparator: \.isWhitespace).reversed() {
            let candidate = result.isEmpty ? String(word) : word + " " + result
            let needed = (candidate as NSString).size(withAttributes: [.font: font]).width
            if !result.isEmpty && needed.rounded(.up) > width { break }
            result = candidate
        }
        return result
    }
    static let appearOffset: CGFloat = 20
    static let appearInitialScale: CGFloat = 0.5
    
    @ObservedObject var viewModel: IndicatorViewModel
    @Environment(\.colorScheme) private var colorScheme
    
    private var backgroundColor: Color {
        colorScheme == .dark
            ? Color.black.opacity(0.24)
            : Color.white.opacity(0.24)
    }
    
    var body: some View {

        let rect = RoundedRectangle(cornerRadius: 24)
        
        VStack(spacing: 12) {
            switch viewModel.state {
            case .connecting:
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(width: 24)
                    
                    Text("Connecting...")
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                
            case .recording:
                HStack(spacing: Self.iconSpacing) {
                    if viewModel.isLiveOutputPaused {
                        Image(systemName: "pause.circle.fill")
                            .foregroundColor(.orange)
                            .frame(width: Self.iconWidth)
                            .accessibilityLabel("Typing paused, text is saved to history")
                    } else {
                        RecordingIndicator(isBlinking: viewModel.isBlinking)
                            .frame(width: Self.iconWidth)
                    }
                    
                    if viewModel.isConfirmingCancel {
                        Text("Press Esc to cancel")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.orange)
                            .transition(.opacity)
                    } else if !viewModel.liveText.isEmpty {
                        Text(Self.lastWords(of: viewModel.liveText))
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.head)
                    } else {
                        Text("Recording...")
                            .font(.system(size: 13, weight: .semibold))
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(.easeInOut(duration: 0.2), value: viewModel.isConfirmingCancel)
                
            case .decoding:
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(width: 24)
                    
                    Text("Transcribing...")
                        .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                
            case .busy:
                HStack(spacing: 8) {
                    Image(systemName: "hourglass")
                        .foregroundColor(.orange)
                        .frame(width: 24)

                    Text("Processing...")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.orange)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

            case .noMicrophone:
                HStack(spacing: 8) {
                    Image(systemName: "mic.slash")
                        .foregroundColor(.orange)
                        .frame(width: 24)

                    Text("No microphone")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.orange)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

            case .idle:
                EmptyView()
            }
        }
        .padding(.horizontal, Self.horizontalPadding)
        .frame(height: Self.cardSize.height)
        .background {
            rect
                .fill(backgroundColor)
                .background {
                    rect
                        .fill(Material.thinMaterial)
                }
        }
        .overlay(alignment: .bottom) {
            if viewModel.isConfirmingCancel {
                CancelConfirmationBar()
            }
        }
        .clipShape(rect)
        .frame(width: Self.cardSize.width)
        // The ideal size of the root view must match the panel: NSHostingView
        // resizes the window down to SwiftUI's ideal size, and a window sized
        // to the bare card clips the appear offset, bounce overshoot and shadow.
        .frame(width: Self.windowSize.width, height: Self.windowSize.height)
        // The appear/hide animation is NOT done in SwiftUI on purpose:
        // animating scaleEffect/offset/opacity re-rasterizes the card (material
        // + gradients + shadow) on the CPU every frame and stalls the main
        // thread in CABackingStoreUpdate/wait_for_synchronize (20-60 ms per
        // frame in traces). IndicatorWindowManager animates the hosting view's
        // layer with CASpringAnimation instead: content is drawn once and the
        // spring runs entirely in the render server on the GPU.
    }
}

struct IndicatorWindowPreview: View {
    @StateObject private var recordingVM = {
        let vm = IndicatorViewModel()
//        vm.startRecording()
        return vm
    }()
    
    @StateObject private var decodingVM = {
        let vm = IndicatorViewModel()
        vm.state = .decoding
        return vm
    }()
    
    var body: some View {
        VStack(spacing: 20) {
            IndicatorWindow(viewModel: recordingVM)
            IndicatorWindow(viewModel: decodingVM)
        }
        .padding()
        .frame(height: 200)
        .background(Color(.windowBackgroundColor))
    }
}

#Preview {
    IndicatorWindowPreview()
}
