import AVFoundation
import Foundation
import XCTest
@testable import OpenSuperWhisper

final class PCMRecordingTests: XCTestCase {
    func testResamplingDoesNotDependOnInputChunkBoundaries() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let frameCount = 65760
        let source = (0..<frameCount).map { Float(0.2 * sin(Double($0) * 2 * .pi * 937 / 48000)) }
        func record(chunkSize: Int) throws -> [Float] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pcm-chunks-\(UUID()).wav")
            defer { try? FileManager.default.removeItem(at: url) }
            var streamed: [Float] = []
            let writer = try PCMRecordingWriter(url: url, inputFormat: format) { streamed += $0 }
            for offset in stride(from: 0, to: frameCount, by: chunkSize) {
                let count = min(chunkSize, frameCount - offset)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
                buffer.frameLength = AVAudioFrameCount(count)
                source.withUnsafeBufferPointer {
                    buffer.floatChannelData![0].update(from: $0.baseAddress! + offset, count: count)
                }
                try writer.append(buffer)
            }
            XCTAssertFalse(streamed.isEmpty, "Audio must be delivered before stop")
            let recorded = try writer.finish().samples
            XCTAssertTrue(streamed == recorded, "Live PCM must include the resampler tail exactly once")
            return recorded
        }
        let whole = try record(chunkSize: frameCount)
        for chunkSize in [17, 1024, 4096] {
            let chunked = try record(chunkSize: chunkSize)
            XCTAssertEqual(chunked.count, whole.count)
            XCTAssertLessThanOrEqual(zip(chunked, whole).map { abs($0 - $1) }.max() ?? 0, 1 / 32768)
        }
    }

    func testPreparedSamplesMatchSavedWAVAcrossRatesAndChannels() async throws {
        for (rate, channelCount, duration) in [(16000.0, 1, 1.37), (44100.0, 1, 1.37),
                                               (48000.0, 2, 12.345), (48000.0, 4, 12.345)] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pcm-\(UUID()).wav")
            defer { try? FileManager.default.removeItem(at: url) }
            let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channelCount)))
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                                    interleaved: false, channelLayout: layout))
            let writer = try PCMRecordingWriter(url: url, inputFormat: format)
            let frameCount = Int(rate * duration)
            let chunkSizes = [1, 333, 4096, 17, 8192]
            var offset = 0
            var chunk = 0
            while offset < frameCount {
                let count = min(chunkSizes[chunk % chunkSizes.count], frameCount - offset)
                let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
                buffer.frameLength = AVAudioFrameCount(count)
                for channel in 0..<channelCount {
                    for frame in 0..<count {
                        let time = Double(offset + frame) / rate
                        let amplitude = channel == 0 || time > duration / 2 ? 0.2 : 0.0
                        buffer.floatChannelData![channel][frame] = Float(amplitude * sin(time * Double(300 + channel * 137) * 2 * .pi))
                    }
                }
                try writer.append(buffer)
                offset += count
                chunk += 1
            }
            let recorded = try writer.finish()
            XCTAssertEqual(recorded.duration, duration, accuracy: 0.002)
            let tailEnergy = recorded.samples.suffix(160).reduce(Float(0)) { $0 + $1 * $1 }
            XCTAssertGreaterThan(tailEnergy, 0.01)
            let engine = WhisperEngine()
            let converted = try await engine.convertAudioToPCM(fileURL: url)
            let fromFile = try XCTUnwrap(converted)
            XCTAssertEqual(recorded.samples.count, fromFile.count)
            let difference = zip(recorded.samples, fromFile).map { abs($0 - $1) }.max() ?? 0
            XCTAssertEqual(difference, 0, "rate=\(rate), channels=\(channelCount)")
        }
    }

    @MainActor
    func testServiceDecodesPreparedAudioWithoutReadingTheFile() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let model = root.appendingPathComponent("ggml-tiny.en.bin")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: model.path))
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("pcm-speech-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: output) }
        let audio = try Self.prepare(file: root.appendingPathComponent("jfk.wav"), output: output)
        let original = AppPreferences.shared.selectedWhisperModelPath
        AppPreferences.shared.selectedWhisperModelPath = model.path
        defer { AppPreferences.shared.selectedWhisperModelPath = original }
        let engine = WhisperEngine()
        try await engine.initialize()
        var settings = Settings()
        settings.selectedLanguage = "en"
        settings.initialPrompt = ""
        settings.temperature = 0
        settings.useBeamSearch = false
        let fromFile = try await engine.transcribeAudio(url: output, settings: settings)
        let service = TranscriptionService(engine: engine)
        service.prepareForRecording()
        let fromPCM = try await service.transcribeAudio(
            url: output.appendingPathExtension("does-not-exist"), settings: settings, pcmSamples: audio.samples
        )
        XCTAssertEqual(fromPCM, fromFile)
        XCTAssertTrue(fromPCM.lowercased().contains("your country"))
        XCTAssertFalse(engine.hasPreparedState)
    }

    func testCaptureBuffersPreserveBuiltInAndHeadsetPCM() throws {
        for (rate, channels, type, interleaved) in [
            (48000.0, AVAudioChannelCount(1), AVAudioCommonFormat.pcmFormatFloat32, false),
            (16000.0, 1, .pcmFormatInt16, true),
            (44100.0, 2, .pcmFormatFloat32, false)
        ] {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: type, sampleRate: rate,
                                                     channels: channels, interleaved: interleaved))
            let frames = AVAudioFrameCount(rate / 10)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            pcm.frameLength = frames
            for channel in 0..<Int(channels) {
                for frame in 0..<Int(frames) {
                    let sample = Float(0.25 * sin(Double(frame) * 2 * .pi * 440 / rate))
                    if type == .pcmFormatFloat32 { pcm.floatChannelData![channel][frame] = sample }
                    else { pcm.int16ChannelData![channel][frame] = Int16(sample * 32768) }
                }
            }

            var sample: CMSampleBuffer?
            XCTAssertEqual(CMAudioSampleBufferCreateWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
                makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
                sampleCount: Int(frames), presentationTimeStamp: .zero, packetDescriptions: nil,
                sampleBufferOut: &sample), noErr)
            let block = try XCTUnwrap(sample)
            XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(
                block, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0,
                bufferList: pcm.audioBufferList), noErr)
            XCTAssertEqual(CMSampleBufferSetDataReady(block), noErr)
            let captured = try PCMRecordingSession.pcmBuffer(from: block)
            XCTAssertEqual(captured.frameLength, frames)
            XCTAssertEqual(captured.format.channelCount, channels)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
            defer { try? FileManager.default.removeItem(at: url) }
            var streamed: [Float] = []
            let writer = try PCMRecordingWriter(url: url, inputFormat: captured.format) { streamed += $0 }
            for _ in 0..<10 { try writer.append(captured) }
            let audio = try writer.finish()
            XCTAssertEqual(audio.duration, 1, accuracy: 0.001)
            XCTAssertTrue(streamed == audio.samples)
            XCTAssertGreaterThan(audio.samples.max() ?? 0, 0.2)
            XCTAssertLessThan(audio.samples.min() ?? 0, -0.2)
        }
    }

    func testMissingInputCannotSilentlyUseAnotherMicrophone() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        XCTAssertThrowsError(try PCMRecordingSession(url: url, deviceID: "missing-\(UUID())")) { error in
            XCTAssertEqual(error as? MicrophoneCaptureError, .unavailable)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    // Regression for CoreAudio !dev (560227702). Use a Bluetooth headset for
    // macOS input and output, then run with TEST_RUNNER_OSW_TEST_BLUETOOTH_ROUTE=1.
    @MainActor
    func testBuiltInRecordingKeepsBluetoothSystemInput() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OSW_TEST_BLUETOOTH_ROUTE"] == "1")
        try XCTSkipUnless(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                          "Microphone permission is required")
        let service = MicrophoneService.shared
        let systemInput = try XCTUnwrap(service.getCurrentSystemDefaultInputDevice())
        let headset = try XCTUnwrap(service.availableMicrophones.first {
            service.getCoreAudioDeviceID(for: $0) == systemInput
        })
        try XCTSkipUnless(service.isBluetoothMicrophone(headset), "Select the headset as the macOS input")
        let builtIn = try XCTUnwrap(service.availableMicrophones.first { $0.isBuiltIn && $0 != headset })
        let previous = service.currentMicrophone
        service.currentMicrophone = builtIn
        defer { service.currentMicrophone = previous }

        let started = expectation(forNotification: AVCaptureSession.didStartRunningNotification, object: nil) { note in
            guard let session = note.object as? AVCaptureSession else { return false }
            let inputs = session.inputs.compactMap { ($0 as? AVCaptureDeviceInput)?.device.uniqueID }
            return inputs == [builtIn.id]
        }
        let recorder = AudioRecorder.shared
        let id = UUID()
        recorder.startRecording(sessionID: id)
        defer { recorder.cancelRecording() }
        await fulfillment(of: [started], timeout: 10)
        XCTAssertEqual(service.getCurrentSystemDefaultInputDevice(), systemInput)
        try await Task.sleep(for: .seconds(1.5))
        if let failure = recorder.startFailure, failure.sessionID == id {
            XCTFail(failure.message)
            return
        }
        XCTAssertEqual(service.getCurrentSystemDefaultInputDevice(), systemInput)
        let result = await recorder.stopRecording()
        let audio = try XCTUnwrap(result)
        defer { try? FileManager.default.removeItem(at: audio.url) }
        XCTAssertGreaterThanOrEqual(audio.duration, AudioRecorder.minimumRecordingDuration)
        XCTAssertEqual(service.getCurrentSystemDefaultInputDevice(), systemInput)
    }

    func testMicrophoneCaptureProducesPCMAndWAV() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OSW_TEST_MICROPHONE"] == "1")
        try XCTSkipUnless(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                          "Microphone permission is required")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pcm-microphone-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let device = try XCTUnwrap(AVCaptureDevice.default(for: .audio))
        let session = try PCMRecordingSession(url: url, deviceID: device.uniqueID)
        try session.start()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let recording = try session.finish()
        XCTAssertGreaterThan(recording.duration, 1)
        let converted = try await WhisperEngine().convertAudioToPCM(fileURL: url)
        let fromFile = try XCTUnwrap(converted)
        XCTAssertEqual(recording.samples.count, fromFile.count)
        XCTAssertEqual(zip(recording.samples, fromFile).map { abs($0 - $1) }.max(), 0)
    }

    static func prepare(file input: URL, output: URL) throws -> RecordedAudio {
        let file = try AVAudioFile(forReading: input)
        let writer = try PCMRecordingWriter(url: output, inputFormat: file.processingFormat)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096))
        while file.framePosition < file.length {
            try file.read(into: buffer)
            if buffer.frameLength == 0 { break }
            try writer.append(buffer)
        }
        return try writer.finish()
    }
}
