import AVFoundation
import Foundation

struct RecordedAudio {
    let url: URL
    let samples: [Float]

    var duration: TimeInterval { Double(samples.count) / 16000 }
}

struct RecordingCaptureError: Error {
    let audio: RecordedAudio
    let underlying: Error
}

final class PCMRecordingWriter {
    private let url: URL
    private var file: AVAudioFile?
    private let converter: AVAudioConverter
    private let output: AVAudioPCMBuffer
    private var channels: [[Float]]

    private let onSamples: (([Float]) -> Void)?

    init(url: URL, inputFormat: AVAudioFormat, onSamples: (([Float]) -> Void)? = nil) throws {
        self.onSamples = onSamples
        self.url = url
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | inputFormat.channelCount) else {
            throw TranscriptionError.audioConversionFailed
        }
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                   interleaved: true, channelLayout: layout)
        guard let converter = AVAudioConverter(from: inputFormat, to: format),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw TranscriptionError.audioConversionFailed
        }
        self.converter = converter
        self.output = output
        channels = Array(repeating: [], count: Int(format.channelCount))
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        converter.channelMap = (0..<inputFormat.channelCount).map { NSNumber(value: $0) }
        file = try AVAudioFile(forWriting: url, settings: format.settings,
                              commonFormat: .pcmFormatInt16, interleaved: true)
    }

    func append(_ buffer: AVAudioPCMBuffer) throws {
        guard file != nil else { throw TranscriptionError.audioConversionFailed }
        guard buffer.format == converter.inputFormat else { throw MicrophoneCaptureError.formatChanged }
        var consumed = false
        try convert { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
    }

    func finish() throws -> RecordedAudio {
        guard file != nil else { throw TranscriptionError.audioConversionFailed }
        try convert { _, status in
            status.pointee = .endOfStream
            return nil
        }
        file = nil
        return RecordedAudio(url: url, samples: mixedSamples())
    }

    func closeAfterFailure() -> RecordedAudio {
        file = nil
        return RecordedAudio(url: url, samples: mixedSamples())
    }

    private func convert(_ input: @escaping AVAudioConverterInputBlock) throws {
        guard let file else { throw TranscriptionError.audioConversionFailed }
        var status = AVAudioConverterOutputStatus.haveData
        while status == .haveData {
            output.frameLength = 0
            var error: NSError?
            status = converter.convert(to: output, error: &error, withInputFrom: input)
            if let error { throw error }
            guard status != .error else { throw TranscriptionError.audioConversionFailed }
            guard output.frameLength > 0 else { continue }
            try file.write(from: output)
            let data = output.int16ChannelData![0]
            let start = channels[0].count
            let count = channels.count
            for channel in 0..<count {
                for frame in 0..<Int(output.frameLength) {
                    channels[channel].append(Float(data[frame * count + channel]) / 32768)
                }
            }
            if let onSamples {
                let range = start..<channels[0].count
                let mono = count == 1 ? Array(channels[0][range]) : range.map { frame in
                    channels.reduce(Float.zero) { $0 + $1[frame] } / Float(count)
                }
                onSamples(mono)
            }
        }
    }

    private func mixedSamples() -> [Float] {
        if channels.count == 1 { return channels[0] }
        let frameCount = channels[0].count
        let workers = frameCount > 160000 ? ProcessInfo.processInfo.activeProcessorCount : 1
        let framesPerWorker = frameCount / workers
        let inputChunkSize = workers == 1 ? 1_048_576 : 262_144
        let chunkSize = min(inputChunkSize, max(8 * 1024 * 1024 / (channels.count * 4), 65536))
        var result = [Float]()
        result.reserveCapacity(frameCount)
        for worker in 0..<workers {
            let start = worker * framesPerWorker
            let end = worker == workers - 1 ? frameCount : start + framesPerWorker
            for offset in stride(from: start, to: end, by: chunkSize) {
                let range = offset..<min(offset + chunkSize, end)
                let active = channels.indices.filter { channel in
                    var energy: Float = 0
                    for sample in channels[channel][range] { energy += sample * sample }
                    return sqrtf(energy / Float(range.count)) > 0.0001
                }
                let selected = active.isEmpty ? Array(channels.indices) : active
                let normalization = 1 / Float(selected.count)
                for frame in range {
                    var sample: Float = 0
                    for channel in selected { sample += channels[channel][frame] }
                    result.append(sample * normalization)
                }
            }
        }
        return result
    }
}

enum MicrophoneCaptureError: LocalizedError {
    case unavailable, cannotStart, noSamples, formatChanged

    var errorDescription: String? {
        switch self {
        case .unavailable: return "The selected microphone is no longer available. Choose another input."
        case .cannotStart: return "Could not start the selected microphone. Reconnect it or select another input."
        case .noSamples: return "No audio arrived from the microphone. Check the input device and try again."
        case .formatChanged: return "The microphone format changed during recording. Start a new recording."
        }
    }
}

/// Capture the selected input directly. AVAudioEngine's default route may
/// aggregate the built-in mic with a Bluetooth output that's changing profiles.
final class PCMRecordingSession: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let queue = DispatchQueue(label: "com.opensuperwhisper.pcm", qos: .userInitiated)
    private let url: URL
    private let onSamples: (([Float]) -> Void)?
    private let onFirstBuffer: () -> Void
    private let onFailure: (Error) -> Void
    private var errorObserver: NSObjectProtocol?

    // Only accessed on queue. Negotiate the converter from the first real
    // sample, since connecting a headset may change its format during startup.
    private var writer: PCMRecordingWriter?
    private var failure: Error?
    private var stopped = false

    init(url: URL, deviceID: String, onSamples: (([Float]) -> Void)? = nil,
         onFirstBuffer: @escaping () -> Void = {}, onFailure: @escaping (Error) -> Void = { _ in }) throws {
        self.url = url
        self.onSamples = onSamples
        self.onFirstBuffer = onFirstBuffer
        self.onFailure = onFailure
        super.init()
        guard let device = AVCaptureDevice(uniqueID: deviceID), device.isConnected,
              device.hasMediaType(.audio) else { throw MicrophoneCaptureError.unavailable }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw MicrophoneCaptureError.cannotStart }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw MicrophoneCaptureError.cannotStart }
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: queue)
        errorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
        ) { [weak self] notification in
            let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error ?? MicrophoneCaptureError.cannotStart
            self?.queue.async { [weak self] in self?.recordFailure(error) }
        }
    }

    deinit {
        if let errorObserver { NotificationCenter.default.removeObserver(errorObserver) }
    }

    static func pcmBuffer(from sample: CMSampleBuffer) throws -> AVAudioPCMBuffer {
        let frames = CMSampleBufferGetNumSamples(sample)
        guard frames > 0, frames <= Int(Int32.max), CMSampleBufferDataIsReady(sample),
              let description = CMSampleBufferGetFormatDescription(sample),
              CMFormatDescriptionGetMediaType(description) == kCMMediaType_Audio,
              CMFormatDescriptionGetMediaSubType(description) == kAudioFormatLinearPCM,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              asbd.pointee.mSampleRate > 0, asbd.pointee.mChannelsPerFrame > 0
        else { throw TranscriptionError.audioConversionFailed }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
        else { throw TranscriptionError.audioConversionFailed }
        pcm.frameLength = AVAudioFrameCount(frames)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sample, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList)
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return pcm
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !stopped, failure == nil, CMSampleBufferGetNumSamples(sample) > 0 else { return }
        do {
            let buffer = try Self.pcmBuffer(from: sample)
            if let writer {
                try writer.append(buffer)
            } else {
                let first = try PCMRecordingWriter(url: url, inputFormat: buffer.format, onSamples: onSamples)
                writer = first
                try first.append(buffer)
                onFirstBuffer()
            }
        } catch { recordFailure(error) }
    }

    private func recordFailure(_ error: Error) {
        guard !stopped, failure == nil else { return }
        failure = error
        onFailure(error)
    }

    func start() throws {
        session.startRunning()
        guard session.isRunning else {
            cancel()
            throw queue.sync { failure ?? MicrophoneCaptureError.cannotStart }
        }
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.writer == nil else { return }
            self.recordFailure(MicrophoneCaptureError.noSamples)
        }
    }

    private func stop() {
        session.stopRunning()
        output.setSampleBufferDelegate(nil, queue: nil)
        queue.sync { stopped = true }
    }

    func cancel() { stop() }

    func finish() throws -> RecordedAudio {
        stop()
        return try queue.sync {
            guard let writer else { throw failure ?? MicrophoneCaptureError.noSamples }
            do {
                if let failure { throw failure }
                return try writer.finish()
            } catch {
                throw RecordingCaptureError(audio: writer.closeAfterFailure(), underlying: error)
            }
        }
    }
}
