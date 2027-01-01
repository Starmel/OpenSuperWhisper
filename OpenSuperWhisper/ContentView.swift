//
//  ContentView.swift
//  OpenSuperWhisper
//
//  Created by user on 05.02.2025.
//

import AVFoundation
import Combine
import KeyboardShortcuts
import SwiftUI
import UniformTypeIdentifiers

@MainActor
class ContentViewModel: ObservableObject {
    @Published var state: RecordingState = .idle
    @Published var isBlinking = false
    @Published var recorder: AudioRecorder = .shared
    @Published var transcriptionService = TranscriptionService.shared
    @Published var transcriptionQueue = TranscriptionQueue.shared
    @Published var recordingStore = RecordingStore.shared
    @Published var recordings: [Recording] = []
    @Published var isLoadingMore = false
    @Published var canLoadMore = true
    @Published var recordingDuration: TimeInterval = 0
    /// A live dictation started in this window is shown as a temporary card at
    /// the top of the list until it is saved, discarded or cancelled.
    @Published var isLiveDictation = false
    @Published var liveText = ""
    private var live: TinyLiveSession?
    @Published var microphoneService = MicrophoneService.shared
    @Published var shouldClearSearch = false
    
    @Published private(set) var loadingError: String?
    private var pageTask: Task<Void, Never>?
    private var pageRequestID: UUID?
    private let fetchPage: (String, Int, Int) async throws -> [Recording]
    private var currentPage = 0
    private let pageSize = 100
    private var currentSearchQuery = ""
    private var blinkTimer: Timer?
    private var recordingSessionID: UUID?
    private var recordingStartTime: Date?
    private var durationTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    
    init(fetchPage: ((String, Int, Int) async throws -> [Recording])? = nil) {
        self.fetchPage = fetchPage ?? { query, limit, offset in
            if query.isEmpty {
                return try await RecordingStore.shared.fetchRecordings(limit: limit, offset: offset)
            }
            return try await RecordingStore.shared.searchRecordingsAsync(query: query, limit: limit, offset: offset)
        }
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

        // The view reads these through nested objects, which SwiftUI does not
        // observe; forward exactly the changes the UI depends on.
        Publishers.MergeMany(
            transcriptionService.$isLoading.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            transcriptionService.$isTranscribing.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            transcriptionQueue.$isProcessing.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            microphoneService.$availableMicrophones.map { _ in () }.eraseToAnyPublisher(),
            microphoneService.$currentMicrophone.map { _ in () }.eraseToAnyPublisher()
        )
        .dropFirst(5)
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.objectWillChange.send() }
        .store(in: &cancellables)

        recorder.$isConnecting
            .receive(on: RunLoop.main)
            .sink { [weak self] isConnecting in
                guard let self = self else { return }
                if isConnecting && self.recorder.isConnecting && RecordingSessionController.shared.isCapturing && self.state != .decoding {
                    self.state = .connecting
                    self.stopBlinking()
                    self.stopDurationTimer()
                    self.recordingDuration = 0
                } else if !isConnecting && !self.recorder.isConnecting && !self.recorder.isRecording && self.state == .connecting {
                    // The session ended (cancel, stop or failure) before the
                    // microphone finished connecting.
                    self.state = .idle
                }
            }
            .store(in: &cancellables)
        
        recorder.$isRecording
            .receive(on: RunLoop.main)
            .sink { [weak self] isRecording in
                guard let self = self else { return }
                if isRecording && self.recorder.isRecording && RecordingSessionController.shared.isCapturing && self.state != .decoding {
                    self.state = .recording
                    self.startBlinking()
                    self.startDurationTimerIfNeeded()
                } else if !isRecording && !self.recorder.isRecording && self.state == .recording {
                    self.state = .idle
                    self.stopBlinking()
                    self.stopDurationTimer()
                    self.recordingDuration = 0
                }
            }
            .store(in: &cancellables)
    }
    
    func loadInitialData() {
        search(query: "")
    }

    /// Reloads what is currently shown after the store changed: same query,
    /// same number of loaded pages, and the old rows stay on screen until the
    /// new ones arrive (no empty-state flash, no scroll jump).
    func refresh() {
        guard currentPage > 0 else {
            if pageTask == nil { loadMore() }
            return
        }
        pageTask?.cancel()
        isLoadingMore = true
        loadingError = nil
        let id = UUID()
        pageRequestID = id
        let query = currentSearchQuery
        let pages = currentPage
        let limit = pages * pageSize
        pageTask = Task {
            defer {
                if pageRequestID == id {
                    isLoadingMore = false
                    pageTask = nil
                }
            }
            do {
                var result = try await fetchPage(query, limit, 0)
                try Task.checkCancellation()
                guard pageRequestID == id else { return }
                // isRegeneration lives only in memory; carry it over.
                let regenerating = Set(recordings.filter(\.isRegeneration).map(\.id))
                for index in result.indices where regenerating.contains(result[index].id) {
                    result[index].isRegeneration = true
                }
                recordings = result
                canLoadMore = result.count == limit
                currentPage = pages
            } catch {
                guard pageRequestID == id, !Task.isCancelled else { return }
                loadingError = error.localizedDescription
            }
        }
    }

    func loadMore() {
        guard !isLoadingMore && canLoadMore else { return }
        isLoadingMore = true
        loadingError = nil
        let id = UUID()
        pageRequestID = id
        let page = currentPage
        let query = currentSearchQuery
        let limit = pageSize
        pageTask = Task {
            defer {
                if pageRequestID == id {
                    isLoadingMore = false
                    pageTask = nil
                }
            }
            do {
                let result = try await fetchPage(query, limit, page * limit)
                try Task.checkCancellation()
                guard pageRequestID == id else { return }
                if page == 0 { recordings = result }
                else { recordings.append(contentsOf: result) }
                canLoadMore = result.count == limit
                currentPage = page + 1
            } catch {
                guard pageRequestID == id, !Task.isCancelled else { return }
                loadingError = error.localizedDescription
            }
        }
    }

    func search(query: String) {
        pageTask?.cancel()
        pageRequestID = nil
        isLoadingMore = false
        currentSearchQuery = query
        currentPage = 0
        canLoadMore = true
        recordings = []
        loadMore()
    }

    func handleProgressUpdate(id: UUID, transcription: String?, progress: Float, status: RecordingStatus, isRegeneration: Bool?) {
        if let index = recordings.firstIndex(where: { $0.id == id }) {
            if let transcription = transcription {
                recordings[index].transcription = transcription
            }
            recordings[index].progress = progress
            recordings[index].status = status
            if let isRegeneration = isRegeneration {
                recordings[index].isRegeneration = isRegeneration
            }
        }
    }
    
    func deleteRecording(_ recording: Recording) {
        recordingStore.deleteRecording(recording)
    }
    
    func deleteAllRecordings() {
        recordingStore.deleteAllRecordings()
    }

    var isRecording: Bool {
        recorder.isRecording
    }
    
    private func endLiveDictation() {
        live?.cancel()
        live = nil
        liveText = ""
        isLiveDictation = false
    }

    /// Discards the recording in progress together with its temporary card.
    func cancelRecording() {
        guard state == .recording || state == .connecting else { return }
        recorder.cancelRecording()
        resetAfterRecordingFailure()
    }

    /// Swaps the temporary card for the saved recording in a single update.
    func showSavedRecording(_ recording: Recording) {
        endLiveDictation()
        if !currentSearchQuery.isEmpty {
            shouldClearSearch = true
            currentSearchQuery = ""
        }
        // The store's change notification may already have reloaded the list.
        if !recordings.contains(where: { $0.id == recording.id }) {
            recordings.insert(recording, at: 0)
        }
    }

    func resetAfterRecordingFailure() {
        endLiveDictation()
        RecordingSessionController.shared.finish(recordingSessionID)
        recordingSessionID = nil
        state = .idle
        stopBlinking()
        stopDurationTimer()
        recordingDuration = 0
    }

    func startRecording() {
        guard microphoneService.getActiveMicrophone() != nil else { return }
        guard let id = RecordingSessionController.shared.begin(stop: { self.decodeRecording() }) else { return }
        recordingSessionID = id

        if microphoneService.isActiveMicrophoneRequiresConnection() {
            state = .connecting
            stopBlinking()
            stopDurationTimer()
            recordingDuration = 0
        } else {
            state = .recording
            startBlinking()
            recordingStartTime = Date()
            recordingDuration = 0
            startDurationTimerIfNeeded()
        }
        
        if TinyDictationMode.current != .standard {
            // The main window has no external insertion target.
            var committed = ""
            live = TinyLiveSession(mode: .preview) { [weak self] delta, partial in
                guard let self, self.recordingSessionID == id else { return }
                committed += delta
                self.liveText = (committed + " " + partial).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            isLiveDictation = true
        }
        recorder.startRecording(sessionID: id, onSamples: live?.push)
    }

    func startDecoding() {
        if RecordingSessionController.shared.hasSession {
            RecordingSessionController.shared.requestStop()
        }
    }

    private func decodeRecording() {
        state = .decoding
        stopBlinking()
        stopDurationTimer()
        
        IndicatorWindowManager.shared.hide()

        Task { [weak self] in
            guard let self = self else { return }
            let sessionID = self.recordingSessionID
            defer {
                self.endLiveDictation()
                RecordingSessionController.shared.finish(sessionID)
                self.recordingSessionID = nil
            }
            if let audio = await self.recorder.stopRecording() {
                let tempURL = audio.url
                do {
                    print("start decoding...")
                    let duration = audio.duration
                    let text: String
                    if let live, let result = try? await live.finish() {
                        text = result
                    } else {
                        text = try await transcriptionService.transcribeAudio(url: tempURL, settings: Settings(), pcmSamples: audio.samples)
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

                        do { try await self.recordingStore.addRecordingSync(newRecording) }
                        catch { throw PreservedAudioError(url: newRecording.url, underlying: error) }
                        await MainActor.run {
                            self.showSavedRecording(newRecording)
                        }

                        print("Transcription result: \(text)")
                    }
                } catch {
                    let source = (error as? PreservedAudioError)?.url ?? audio.url
                    await self.recordingStore.preserveFailedDictation(RecordedAudio(url: source, samples: audio.samples), error: error)
                }

                await MainActor.run {
                    self.state = .idle
                    self.recordingDuration = 0
                }
            } else {
                await MainActor.run {
                    self.state = .idle
                    self.recordingDuration = 0
                }
            }
        }
    }

    private func stopDurationTimer() {
        durationTimer?.invalidate()
        durationTimer = nil
        recordingStartTime = nil
    }
    
    private func startDurationTimerIfNeeded() {
        guard durationTimer == nil else { return }
        if recordingStartTime == nil {
            recordingStartTime = Date()
            recordingDuration = 0
        }
        durationTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let startTime = Date()
            Task { @MainActor in
                if let recordingStartTime = self.recordingStartTime {
                    self.recordingDuration = startTime.timeIntervalSince(recordingStartTime)
                }
            }
        }
        RunLoop.main.add(durationTimer!, forMode: .common)
    }

    private func startBlinking() {
        blinkTimer?.invalidate()
        blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.isBlinking.toggle()
            }
        }
        RunLoop.main.add(blinkTimer!, forMode: .common)
    }

    private func stopBlinking() {
        blinkTimer?.invalidate()
        blinkTimer = nil
        isBlinking = false
    }
}

struct ContentView: View {
    @ObservedObject private var errors = AppErrorCenter.shared
    @StateObject private var viewModel = ContentViewModel()
    @StateObject private var permissionsManager = PermissionsManager()
    @Environment(\.colorScheme) private var colorScheme
    @State private var isSettingsPresented = false
    @State private var searchText = ""
    @State private var debouncedSearchText = ""
    @State private var showDeleteConfirmation = false
    @State private var searchTask: Task<Void, Never>? = nil

    private var currentShortcutDescription: String {
        let mouseButton = MouseButton(rawValue: AppPreferences.shared.mouseButtonHotkey) ?? .none
        if mouseButton != .none {
            return mouseButton.shortSymbol
        }
        let modifierKey = ModifierKey(rawValue: AppPreferences.shared.modifierOnlyHotkey) ?? .none
        if modifierKey != .none {
            return modifierKey.shortSymbol
        } else if let shortcut = KeyboardShortcuts.getShortcut(for: .toggleRecord) {
            return shortcut.description
        }
        return ""
    }
    
    private func performSearch(_ query: String) {
        searchTask?.cancel()
        
        if query.isEmpty {
            debouncedSearchText = ""
            viewModel.search(query: "")
            return
        }
        
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 200_000_000) // 200ms debounce
            
            guard !Task.isCancelled else { return }
            
            await MainActor.run {
                self.debouncedSearchText = query
                viewModel.search(query: query)
            }
        }
    }

    var body: some View {
        VStack {
            if permissionsManager.hasCompletedInitialCheck,
               permissionsManager.isPermissionSetupPresented
            {
                PermissionsView(permissionsManager: permissionsManager)
            } else {
                VStack(spacing: 0) {
                    // Search bar
                    HStack {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(.secondary)

                        TextField("Search in transcriptions", text: $searchText)
                            .textFieldStyle(PlainTextFieldStyle())
                            .onChange(of: searchText) { _, newValue in
                                performSearch(newValue)
                            }

                        if !searchText.isEmpty {
                            Button(action: {
                                searchText = ""
                                debouncedSearchText = ""
                                searchTask?.cancel()
                                viewModel.search(query: "")
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary)
                                    .imageScale(.medium)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                    .background(ThemePalette.panelSurface(colorScheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20)
                            .stroke(ThemePalette.panelBorder(colorScheme), lineWidth: 1)
                    )
                    .cornerRadius(20)
                    .padding([.horizontal, .top])

                    ScrollViewReader { scrollProxy in
                    ScrollView(showsIndicators: false) {
                        if viewModel.isLiveDictation {
                            LiveDictationCard(
                                text: viewModel.liveText,
                                duration: viewModel.recordingDuration,
                                state: viewModel.state,
                                onCancel: { viewModel.cancelRecording() }
                            )
                            .padding(.horizontal)
                            .padding(.top, 16)
                            .id(LiveDictationCard.scrollID)
                            .transition(.opacity)
                        }

                        if viewModel.recordings.isEmpty && viewModel.isLiveDictation && debouncedSearchText.isEmpty {
                            // The temporary card replaces the "no recordings" tip.
                            EmptyView()
                        } else if viewModel.recordings.isEmpty {
                            VStack(spacing: 16) {
                                if !debouncedSearchText.isEmpty {
                                    // Show "no results" for search
                                    Image(systemName: "magnifyingglass")
                                        .font(.system(size: 40))
                                        .foregroundColor(.secondary)
                                        .padding(.top, 40)

                                    Text("No results found")
                                        .font(.headline)
                                        .foregroundColor(.secondary)

                                    Text("Try different search terms")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal)
                                } else {
                                    // Show "start recording" tip
                                    Image(systemName: "arrow.down.circle")
                                        .font(.system(size: 40))
                                        .foregroundColor(.secondary)
                                        .padding(.top, 40)

                                    Text("No recordings yet")
                                        .font(.headline)
                                        .foregroundColor(.secondary)

                                    Text("Tap the record button below to get started")
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal)

                                    if let shortcut = KeyboardShortcuts.getShortcut(for: .toggleRecord) {
                                        VStack(spacing: 8) {
                                            Text("Pro Tip:")
                                                .font(.subheadline)
                                                .foregroundColor(.secondary)

                                            HStack(spacing: 4) {
                                                Text("Press")
                                                    .font(.subheadline)
                                                    .foregroundColor(.secondary)
                                                Text(shortcut.description)
                                                    .font(.system(size: 16, weight: .medium))
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 3)
                                                    .background(Color.secondary.opacity(0.2))
                                                    .cornerRadius(6)
                                                Text("anywhere")
                                                    .font(.subheadline)
                                                    .foregroundColor(.secondary)
                                            }

                                            Text("to quickly record and paste text")
                                                .font(.subheadline)
                                                .foregroundColor(.secondary)
                                        }
                                        .padding(.top, 16)
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity)
                        } else {
                            LazyVStack(spacing: 8) {
                                ForEach(viewModel.recordings) { recording in
                                    RecordingRow(
                                        recording: recording,
                                        searchQuery: debouncedSearchText,
                                        onDelete: {
                                            viewModel.deleteRecording(recording)
                                        },
                                        onRegenerate: {
                                            Task {
                                                await TranscriptionQueue.shared.requeueRecording(recording)
                                            }
                                        }
                                    )
                                    .id(recording.id)
                                    .onAppear {
                                        if recording.id == viewModel.recordings.last?.id {
                                            viewModel.loadMore()
                                        }
                                    }
                                }
                                
                                if viewModel.isLoadingMore {
                                    ProgressView()
                                        .frame(maxWidth: .infinity)
                                        .padding()
                                }
                            }
                            .padding(.horizontal)
                            .padding(.top, viewModel.isLiveDictation ? 0 : 16)
                        }
                    }
                    .onChange(of: viewModel.isLiveDictation) { _, isLive in
                        guard isLive else { return }
                        withAnimation { scrollProxy.scrollTo(LiveDictationCard.scrollID, anchor: .top) }
                    }
                    }
                    .animation(.easeInOut(duration: 0.2), value: viewModel.isLiveDictation)
                    .animation(.easeInOut(duration: 0.2), value: viewModel.recordings.count)
                    .animation(.easeInOut(duration: 0.2), value: debouncedSearchText.isEmpty)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(
                                LinearGradient(
                                    gradient: Gradient(colors: [
                                        ThemePalette.windowBackground(colorScheme).opacity(1),
                                        ThemePalette.windowBackground(colorScheme).opacity(0)
                                    ]),
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(height: 20)
                    }

                    VStack(spacing: 16) {
                        Button(action: {
                            if viewModel.isRecording {
                                viewModel.startDecoding()
                            } else {
                                viewModel.startRecording()
                            }
                        }) {
                            if viewModel.state == .decoding || viewModel.state == .connecting {
                                ProgressView()
                                    .scaleEffect(1.0)
                                    .frame(width: 48, height: 48)
                                    .contentTransition(.symbolEffect(.replace))
                            } else {
                                MainRecordButton(isRecording: viewModel.isRecording)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(viewModel.transcriptionService.isLoading || viewModel.transcriptionService.isTranscribing || viewModel.transcriptionQueue.isProcessing || viewModel.state == .decoding || viewModel.microphoneService.availableMicrophones.isEmpty)
                        .padding(.top, 24)
                        .padding(.bottom, 16)
                        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: viewModel.isRecording)
                        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: viewModel.state)

                        // Нижняя панель с подсказкой и кнопками управления
                        HStack(alignment: .bottom) {
                            VStack(alignment: .leading, spacing: 8) {
                                // Подсказка о шорткате
                                HStack(spacing: 6) {
                                    Text(currentShortcutDescription)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Text("to show mini recorder")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .padding(.leading, 4)

                                // Подсказка о drag-n-drop
                                HStack(spacing: 6) {
                                    Image(systemName: "arrow.down.doc.fill")
                                        .foregroundColor(.secondary)
                                        .imageScale(.medium)
                                    Text("Drop audio file here to transcribe")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .padding(.leading, 4)
                            }

                            Spacer()

                            HStack(spacing: 12) {
                                MicrophonePickerIconView(microphoneService: viewModel.microphoneService)
                                
                                if !viewModel.recordings.isEmpty {
                                    Button(action: {
                                        showDeleteConfirmation = true
                                    }) {
                                        Image(systemName: "trash")
                                            .font(.title3)
                                            .foregroundColor(.secondary)
                                            .frame(width: 32, height: 32)
                                            .background(ThemePalette.panelSurface(colorScheme))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 8)
                                                    .stroke(ThemePalette.panelBorder(colorScheme), lineWidth: 1)
                                            )
                                            .cornerRadius(8)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Delete all recordings")
                                    .confirmationDialog(
                                        "Delete All Recordings",
                                        isPresented: $showDeleteConfirmation,
                                        titleVisibility: .visible
                                    ) {
                                        Button("Delete All", role: .destructive) {
                                            viewModel.deleteAllRecordings()
                                        }
                                        Button("Cancel", role: .cancel) {}
                                    } message: {
                                        Text("Are you sure you want to delete all recordings? This action cannot be undone.")
                                    }
                                    .interactiveDismissDisabled()
                                }
                                
                                Button(action: {
                                    isSettingsPresented.toggle()
                                }) {
                                    Image(systemName: "gear")
                                        .font(.title3)
                                        .foregroundColor(.secondary)
                                        .frame(width: 32, height: 32)
                                        .background(ThemePalette.panelSurface(colorScheme))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8)
                                                .stroke(ThemePalette.panelBorder(colorScheme), lineWidth: 1)
                                        )
                                        .cornerRadius(8)
                                }
                                .buttonStyle(.plain)
                                .help("Settings")
                            }
                        }
                    }
                    .padding()
                }
            }
        }
        .frame(minWidth: 400, idealWidth: 400)
        .background(ThemePalette.windowBackground(colorScheme))
        .onAppear {
            viewModel.loadInitialData()
        }
        .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingProgressDidUpdateNotification)) { notification in
            guard let userInfo = notification.userInfo,
                  let id = userInfo["id"] as? UUID,
                  let progress = userInfo["progress"] as? Float,
                  let status = userInfo["status"] as? RecordingStatus else { return }
            
            let transcription = userInfo["transcription"] as? String
            let isRegeneration = userInfo["isRegeneration"] as? Bool
            
            viewModel.handleProgressUpdate(
                id: id,
                transcription: transcription,
                progress: progress,
                status: status,
                isRegeneration: isRegeneration
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingsDidUpdateNotification)) { _ in
            viewModel.refresh()
        }
        .overlay {
            let isPermissionsGranted = permissionsManager.hasRequiredPermissions

            if viewModel.transcriptionService.isLoading && isPermissionsGranted && !permissionsManager.isPermissionSetupPresented {
                ZStack {
                    Color.black.opacity(0.3)
                    VStack(spacing: 16) {
                        ProgressView()
                            .scaleEffect(1.5)
                        Text("Loading Whisper Model...")
                            .foregroundColor(.white)
                            .font(.headline)
                    }
                }
                .ignoresSafeArea()
            }
        }
        .alert(item: $errors.issue) { issue in
            Alert(title: Text(issue.title), message: Text(issue.message), dismissButton: .default(Text("OK")))
        }
        .onReceive(errors.$issue.compactMap { $0 }) { _ in
            (NSApplication.shared.delegate as? AppDelegate)?.showMainWindow()
        }
        .sheet(isPresented: $errors.needsMicrophoneAccess) {
            MicrophoneAccessView()
        }
        .onReceive(errors.$needsMicrophoneAccess.filter { $0 }) { _ in
            (NSApplication.shared.delegate as? AppDelegate)?.showMainWindow()
        }
        .onReceive(viewModel.$loadingError.compactMap { $0 }) { message in
            errors.report("Recordings could not be loaded", message: message)
        }
        .onReceive(viewModel.transcriptionService.$loadingError.compactMap { $0 }) { message in
            errors.report("Model could not be loaded", message: message)
        }
        .fileDropHandler()
        .sheet(isPresented: $isSettingsPresented) {
            SettingsView()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openSettings)) { _ in
            isSettingsPresented = true
        }
        .onChange(of: viewModel.shouldClearSearch) { _, shouldClear in
            if shouldClear {
                searchText = ""
                debouncedSearchText = ""
                searchTask?.cancel()
                viewModel.shouldClearSearch = false
            }
        }
    }
}

struct PermissionsView: View {
    @ObservedObject var permissionsManager: PermissionsManager

    var body: some View {
        VStack(spacing: 20) {
            Text("Permissions")
                .font(.title)
                .padding()

            PermissionRow(
                isGranted: permissionsManager.isMicrophonePermissionGranted,
                title: "Microphone Access",
                description: "Required for audio recording",
                action: {
                    permissionsManager.requestMicrophonePermissionOrOpenSystemPreferences()
                }
            )

            PermissionRow(
                isGranted: permissionsManager.isAccessibilityPermissionGranted,
                title: "Accessibility Access",
                description: "Required for global keyboard shortcuts",
                action: { permissionsManager.openSystemPreferences(for: .accessibility) }
            )

            PermissionRow(
                isGranted: permissionsManager.isInputMonitoringPermissionGranted,
                title: "Input Monitoring",
                description: "Only needed for single modifier key shortcuts (⌘, ⌥, ⇧, ⌃, Fn). You can continue without it.",
                isOptional: true,
                action: { permissionsManager.requestInputMonitoringPermissionOrOpenSystemPreferences() }
            )

            Spacer()

            if permissionsManager.hasRequiredPermissions {
                HStack {
                    Spacer()
                    Button("Continue") {
                        permissionsManager.continueFromPermissionSetup()
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.roundedRectangle(radius: 8))
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .padding()
    }
}

struct PermissionRow: View {
    let isGranted: Bool
    let title: String
    let description: String
    var isOptional: Bool = false
    let action: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: isGranted ? "checkmark.circle.fill" : (isOptional ? "minus.circle" : "xmark.circle.fill"))
                    .foregroundColor(isGranted ? .green : (isOptional ? .secondary : .red))

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                    if isOptional {
                        Text("Optional")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Spacer()

                if !isGranted {
                    Button("Grant Access") {
                        action()
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.roundedRectangle(radius: 8))
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                }
            }

            Text(description)
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .padding()
        .background(ThemePalette.panelSurface(colorScheme))
        .cornerRadius(10)
    }
}

struct RecordingRow: View {
    let recording: Recording
    let searchQuery: String
    let onDelete: () -> Void
    let onRegenerate: () -> Void
    @StateObject private var audioRecorder = AudioRecorder.shared
    @State private var showTranscription = false
    @State private var isHovered = false
    @Environment(\.colorScheme) private var colorScheme

    private var isPlaying: Bool {
        audioRecorder.isPlaying && audioRecorder.currentlyPlayingURL == recording.url
    }
    
    private var isPending: Bool {
        recording.status == .pending || recording.status == .converting || recording.status == .transcribing
    }
    
    private var isRegenerating: Bool {
        recording.isRegeneration && isPending
    }
    
    private var statusText: String {
        switch recording.status {
        case .pending:
            return "In queue..."
        case .converting:
            return "Converting..."
        case .transcribing:
            return "Transcribing..."
        case .completed:
            return ""
        case .failed:
            return "Failed"
        }
    }
    
    private var displayText: String {
        if recording.transcription.isEmpty || recording.transcription == "Starting transcription..." || recording.transcription == "In queue..." {
            return ""
        }
        return recording.transcription
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isPending && !isRegenerating {
                VStack(alignment: .leading, spacing: 4) {
                    if let sourceFileName = recording.sourceFileName {
                        Text(sourceFileName)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    
                    HStack(spacing: 6) {
                        if recording.status == .pending {
                            Image(systemName: "clock")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                           
                            ZStack {
                                Circle()
                                    .stroke(Color.secondary.opacity(0.2), lineWidth: 2)
                                
                                Circle()
                                    .trim(from: 0, to: CGFloat(recording.progress))
                                    .stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .animation(.linear(duration: 0.1), value: recording.progress)
                            }
                            .frame(width: 16, height: 16)

                            Text("\(Int(recording.progress * 100))%")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                                .contentTransition(.numericText())
                                .animation(.linear(duration: 0.1), value: recording.progress)
                        }
                        
                        Text(statusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        Spacer()
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 4)

                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }
            
            if recording.status == .failed {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundColor(.red)
                        Text("Transcription failed")
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                    
                    if !recording.transcription.isEmpty {
                        Text(recording.transcription)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, isPending && !isRegenerating ? 4 : 8)
            } else if !displayText.isEmpty {
                ZStack(alignment: .topLeading) {
                    TranscriptionView(
                        transcribedText: displayText,
                        searchQuery: searchQuery,
                        isExpanded: $showTranscription
                    )
                    
                    if isRegenerating {
                        ShimmerOverlay()
                            .transition(.opacity.animation(.easeInOut(duration: 0.3)))
                    }
                }
                .padding(.horizontal, 4)
                .padding(.top, isPending && !isRegenerating ? 4 : 8)
            } else if !isPending {
                Text("No speech detected")
                    .font(.body)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }

            Divider()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(recording.timestamp, style: .date)
                        .font(.subheadline)
                        .foregroundColor(.secondary)

                    HStack(spacing: 4) {
                        Text(recording.timestamp, style: .time)
                        Text("·")
                        Text(TextUtil.formatDuration(recording.duration))
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                }
                
                if isRegenerating {
                    Spacer()
                        .frame(width: 2)
                    HStack(spacing: 6) {
                        if recording.status == .pending {
                            Image(systemName: "clock")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            ZStack {
                                Circle()
                                    .stroke(Color.secondary.opacity(0.2), lineWidth: 2)
                                
                                Circle()
                                    .trim(from: 0, to: CGFloat(recording.progress))
                                    .stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .animation(.linear(duration: 0.1), value: recording.progress)
                            }
                            .frame(width: 16, height: 16)

                            Text("\(Int(recording.progress * 100))%")
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                                .contentTransition(.numericText())
                                .animation(.linear(duration: 0.1), value: recording.progress)
                        }
                        
                        Text(statusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .transition(.opacity)
                
                }

                Spacer()

                HStack(spacing: 16) {
                    if !isPending && recording.status != .failed && (isHovered || isPlaying) {
                        // No audio is stored when "Keep audio recordings" is off.
                        if isPlaying || recording.hasStoredAudio {
                        Button(action: {
                            if isPlaying {
                                audioRecorder.stopPlaying()
                            } else {
                                audioRecorder.playRecording(url: recording.url)
                            }
                        }) {
                            Image(systemName: isPlaying ? "stop.circle.fill" : "play.circle.fill")
                                .font(.system(size: 20))
                                .foregroundColor(isPlaying ? .red : ThemePalette.iconAccent(colorScheme))
                                .contentTransition(.symbolEffect(.replace))
                        }
                        .buttonStyle(.plain)
                        .transition(.opacity)
                        }

                        Button(action: {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(
                                recording.transcription, forType: .string
                            )
                        }) {
                            Image(systemName: "doc.on.doc.fill")
                                .font(.system(size: 18))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Copy entire text")
                        .transition(.opacity)
                    }

                    if (recording.status == .completed || recording.status == .failed) && isHovered && recording.canRegenerate {
                        Button(action: {
                            onRegenerate()
                        }) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 18))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Regenerate transcription")
                        .transition(.opacity)
                    }

                    if isHovered || isPlaying || (isPending && !isRegenerating) || recording.status == .failed {
                        Button(action: {
                            if isPlaying {
                                audioRecorder.stopPlaying()
                            }
                            onDelete()
                        }) {
                            Image(systemName: "trash.fill")
                                .font(.system(size: 18))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: isHovered)
                .animation(.easeInOut(duration: 0.2), value: isPlaying)
                .animation(.easeInOut(duration: 0.2), value: isRegenerating)
            }
            .animation(.easeInOut(duration: 0.2), value: isRegenerating)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .background(ThemePalette.cardBackground(colorScheme))
        }
        .background(ThemePalette.cardBackground(colorScheme))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(ThemePalette.cardBorder(colorScheme), lineWidth: 1)
        )
        .onHover { hovering in
            isHovered = hovering
        }
        .padding(.vertical, 4)
    }
}

/// A dictation in progress. Laid out like RecordingRow, which replaces it once
/// saved; the dashed border and dimmed text mark it as not final yet. The
/// record button already signals the recording, so the card does not repeat it.
struct LiveDictationCard: View {
    static let scrollID = "live-dictation"

    let text: String
    let duration: TimeInterval
    let state: RecordingState
    let onCancel: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var isCapturing: Bool { state == .recording || state == .connecting }

    private var statusText: String {
        switch state {
        case .connecting: return "Connecting..."
        case .recording: return "Recording..."
        default: return "Finishing..."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextWithCursor(text: text, isActive: state == .recording)
                .font(.body)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                // A long dictation keeps its newest lines visible.
                .frame(maxWidth: .infinity, maxHeight: 128, alignment: .bottomLeading)
                .clipped()
                .padding(.horizontal, 12)
                .padding(.top, 16)
                .padding(.bottom, 8)

            Divider()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusText)
                        .font(.subheadline)
                    Text(TextUtil.formatDuration(duration))
                        .font(.caption.monospacedDigit())
                }
                .foregroundColor(.secondary)

                Spacer()

                if isCapturing {
                    Button(action: onCancel) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Cancel dictation")
                    .accessibilityLabel("Cancel dictation")
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .background(ThemePalette.cardBackground(colorScheme).opacity(0.4))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        )
        .padding(.vertical, 4)
    }
}

/// Text being dictated with a blinking caret after its last character. The
/// caret is part of the text, so it follows line wrapping; while hidden it is
/// transparent rather than removed, so blinking never reflows the text.
struct TextWithCursor: View {
    let text: String
    let isActive: Bool

    var body: some View {
        // A fixed origin keeps the rhythm when the card is redrawn.
        TimelineView(.periodic(from: Date(timeIntervalSinceReferenceDate: 0), by: 0.5)) { context in
            let isVisible = isActive && Int(context.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
            // The word joiner keeps the caret on the line of the last word.
            Text(text + "\u{2060}")
                + Text("|")
                .foregroundColor(isVisible ? .secondary : .clear)
        }
        .accessibilityLabel(text.isEmpty ? "Waiting for speech" : text)
    }
}

struct ShimmerOverlay: View {
    @State private var phase: CGFloat = 0
    
    var body: some View {
        GeometryReader { geometry in
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.secondary.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(
                            LinearGradient(
                                gradient: Gradient(colors: [
                                    Color.clear,
                                    Color.white.opacity(0.4),
                                    Color.clear
                                ]),
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .offset(x: -geometry.size.width + (phase * geometry.size.width * 2))
                )
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .onAppear {
            withAnimation(
                .linear(duration: 1.2)
                .repeatForever(autoreverses: false)
            ) {
                phase = 1
            }
        }
    }
}

struct TranscriptionView: View {
    let transcribedText: String
    let searchQuery: String
    @Binding var isExpanded: Bool
    @Environment(\.colorScheme) private var colorScheme
    
    @State private var highlightedAttributedString: AttributedString?
    @State private var computeTask: Task<Void, Never>?
    
    private var hasMoreLines: Bool {
        !transcribedText.isEmpty && transcribedText.count > 150
    }
    
    private var highlightedText: Text {
        guard !searchQuery.isEmpty else {
            return Text(transcribedText)
        }
        if let attributed = highlightedAttributedString {
            return Text(attributed)
        }
        return Text(transcribedText)
    }
    
    private func computeHighlighting() {
        computeTask?.cancel()
        
        guard !searchQuery.isEmpty else {
            highlightedAttributedString = nil
            return
        }
        
        let text = transcribedText
        let query = searchQuery
        
        computeTask = Task.detached(priority: .userInitiated) {
            var attributedString = AttributedString(text)
            let searchOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
            
            var searchStartIndex = text.startIndex
            while let range = text.range(of: query, options: searchOptions, range: searchStartIndex..<text.endIndex) {
                guard !Task.isCancelled else { return }
                if let attributedRange = Range(range, in: attributedString) {
                    attributedString[attributedRange].backgroundColor = .yellow
                    attributedString[attributedRange].foregroundColor = .black
                }
                searchStartIndex = range.upperBound
            }
            
            guard !Task.isCancelled else { return }
            
            await MainActor.run {
                self.highlightedAttributedString = attributedString
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if isExpanded {
                    ScrollView {
                        highlightedText
                            .font(.body)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 200)
                    .contentShape(Rectangle())
                    .simultaneousGesture(
                        TapGesture()
                            .onEnded {
                                if hasMoreLines {
                                    isExpanded.toggle()
                                }
                            }
                    )
                } else {
                    if hasMoreLines {
                        Button(action: { isExpanded.toggle() }) {
                            highlightedText
                                .font(.body)
                                .lineLimit(3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .foregroundColor(.primary)
                        }
                        .buttonStyle(.plain)
                    } else {
                        highlightedText
                            .font(.body)
                            .lineLimit(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(8)

            if hasMoreLines {
                Button(action: { isExpanded.toggle() }) {
                    HStack(spacing: 4) {
                        Text(isExpanded ? "Show less" : "Show more")
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    }
                    .foregroundColor(ThemePalette.linkText(colorScheme))
                    .font(.footnote)
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
        }
        .onAppear {
            computeHighlighting()
        }
        .onChange(of: searchQuery) { _, _ in
            computeHighlighting()
        }
        .onChange(of: transcribedText) { _, _ in
            computeHighlighting()
        }
        .onDisappear {
            computeTask?.cancel()
        }
    }
}

struct MicrophonePickerIconView: View {
    @ObservedObject var microphoneService: MicrophoneService
    @State private var showMenu = false
    @Environment(\.colorScheme) private var colorScheme
    
    private var builtInMicrophones: [MicrophoneService.AudioDevice] {
        microphoneService.availableMicrophones.filter { $0.isBuiltIn }
    }
    
    private var externalMicrophones: [MicrophoneService.AudioDevice] {
        microphoneService.availableMicrophones.filter { !$0.isBuiltIn }
    }
    
    var body: some View {
        Button(action: {
            showMenu.toggle()
        }) {
            Image(systemName: microphoneService.availableMicrophones.isEmpty ? "mic.slash" : "mic.fill")
                .font(.title3)
                .foregroundColor(.secondary)
                .frame(width: 32, height: 32)
                .background(ThemePalette.panelSurface(colorScheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(ThemePalette.panelBorder(colorScheme), lineWidth: 1)
                )
                .cornerRadius(8)
        }
        .buttonStyle(.plain)
        .help(microphoneService.currentMicrophone?.displayName ?? "Select microphone")
        .popover(isPresented: $showMenu, arrowEdge: .top) {
            MicrophonePickerMenu(
                builtInMicrophones: builtInMicrophones,
                externalMicrophones: externalMicrophones,
                currentMicrophoneID: microphoneService.currentMicrophone?.id,
                channels: channels,
                selectedChannel: microphoneService.currentMicrophone.flatMap {
                    microphoneService.selectedInputChannel(for: $0, channelCount: channels.count)
                },
                onSelectMicrophone: { microphone in
                    microphoneService.selectMicrophone(microphone)
                    showMenu = false
                },
                onSelectChannel: { channel in
                    if let microphone = microphoneService.currentMicrophone {
                        microphoneService.selectInputChannel(channel, for: microphone)
                    }
                    showMenu = false
                }
            )
            .onAppear(perform: loadChannels)
        }
        .onChange(of: microphoneService.currentMicrophone) { _, _ in
            if showMenu { loadChannels() }
        }
    }
    
    /// Queried when the menu opens (a CoreAudio round-trip), not per render.
    @State private var channels: [MicrophoneService.InputChannel] = []
    
    private func loadChannels() {
        channels = microphoneService.currentMicrophone.map { microphoneService.inputChannels(for: $0) } ?? []
    }
}

/// The microphone popover content. Pure data in, callbacks out, so it can be
/// rendered without audio hardware (previews, snapshot tests).
struct MicrophonePickerMenu: View {
    let builtInMicrophones: [MicrophoneService.AudioDevice]
    let externalMicrophones: [MicrophoneService.AudioDevice]
    let currentMicrophoneID: String?
    /// Input channels of the current microphone; empty hides the section.
    let channels: [MicrophoneService.InputChannel]
    /// nil = all channels mixed.
    let selectedChannel: Int?
    let onSelectMicrophone: (MicrophoneService.AudioDevice) -> Void
    let onSelectChannel: (Int?) -> Void
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if builtInMicrophones.isEmpty && externalMicrophones.isEmpty {
                Text("No microphones available")
                    .foregroundColor(.secondary)
                    .padding()
            } else {
                ForEach(builtInMicrophones) { microphone in
                    row(microphone.displayName, isSelected: microphone.id == currentMicrophoneID) {
                        onSelectMicrophone(microphone)
                    }
                }
                
                if !builtInMicrophones.isEmpty && !externalMicrophones.isEmpty {
                    Divider()
                        .padding(.vertical, 4)
                }
                
                ForEach(externalMicrophones) { microphone in
                    row(microphone.displayName, isSelected: microphone.id == currentMicrophoneID) {
                        onSelectMicrophone(microphone)
                    }
                }
                
                if channels.count > 1 {
                    Divider()
                        .padding(.vertical, 4)
                    
                    Text("Input Channel")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 2)
                    
                    row("All Channels", isSelected: selectedChannel == nil) {
                        onSelectChannel(nil)
                    }
                    
                    // Audio interfaces can expose dozens of inputs.
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(channels) { channel in
                                row(channel.name, isSelected: selectedChannel == channel.index) {
                                    onSelectChannel(channel.index)
                                }
                            }
                        }
                    }
                    .frame(maxHeight: min(CGFloat(channels.count) * 28, 224))
                }
            }
        }
        .frame(minWidth: 200)
        .padding(.vertical, 8)
    }
    
    private func row(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct MainRecordButton: View {
    let isRecording: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var buttonColor: Color {
        ThemePalette.recordButtonBase(colorScheme)
    }

    var body: some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [
                        isRecording ? Color.red.opacity(0.8) : buttonColor.opacity(0.8),
                        isRecording ? Color.red : buttonColor.opacity(0.9)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .frame(width: 48, height: 48)
            .shadow(
                color: isRecording ? .red.opacity(0.5) : buttonColor.opacity(0.3),
                radius: 12,
                x: 0,
                y: 0
            )
            .overlay {
                Circle()
                    .stroke(
                        LinearGradient(
                            colors: [
                                isRecording ? .red.opacity(0.6) : buttonColor.opacity(0.6),
                                isRecording ? .red.opacity(0.3) : buttonColor.opacity(0.3)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            }
            .scaleEffect(isRecording ? 0.9 : 1.0)
            .animation(.spring(response: 0.3, dampingFraction: 0.6), value: isRecording)
    }
}

enum ThemePalette {
    static func windowBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(NSColor.underPageBackgroundColor)
            : .white
    }

    static func panelSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.gray.opacity(0.1)
            : Color(red: 0.95, green: 0.96, blue: 0.98)
    }

    static func panelBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.gray.opacity(0.2)
            : Color(red: 0.86, green: 0.88, blue: 0.92)
    }

    static func cardBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(NSColor.controlBackgroundColor)
            : Color.white
    }

    static func cardBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(NSColor.separatorColor)
            : Color(red: 0.86, green: 0.88, blue: 0.92)
    }

    static func recordButtonBase(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? .white
            : Color(red: 0.35, green: 0.60, blue: 0.92)
    }

    static func iconAccent(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .accentColor : .primary
    }

    static func linkText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .blue : .primary
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}

struct OptionalPermission_Previews: PreviewProvider {
    static var previews: some View {
        ForEach([ColorScheme.light, .dark], id: \.self) { scheme in
            VStack(spacing: 20) {
                ForEach([false, true], id: \.self) { granted in
                    PermissionRow(
                        isGranted: granted,
                        title: "Input Monitoring",
                        description: "Only needed for single modifier key shortcuts (⌘, ⌥, ⇧, ⌃, Fn). You can continue without it.",
                        isOptional: true,
                        action: {}
                    )
                }
                HStack {
                    Spacer()
                    Button("Continue") {}
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.roundedRectangle(radius: 8))
                        .contentShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding()
            .frame(width: 450)
            .preferredColorScheme(scheme)
        }
    }
}
