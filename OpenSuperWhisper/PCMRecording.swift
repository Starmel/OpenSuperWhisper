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

    /// Live consumers queue a limited number of blocks, and capture buffers can
    /// be as short as 10 ms, so samples are handed over in blocks of 100 ms.
    private static let liveBlockSize = 1600
    private let onSamples: (([Float]) -> Void)?
    private var pendingLiveSamples: [Float] = []

    /// `channel` (0-based) records that single input channel as mono, for
    /// multichannel interfaces where the microphone sits on one input. Without
    /// it (or when the device no longer has that channel) all channels are kept.
    init(url: URL, inputFormat: AVAudioFormat, channel: Int? = nil,
         onSamples: (([Float]) -> Void)? = nil) throws {
        self.onSamples = onSamples
        self.url = url
        let selected = MicrophoneService.validChannel(channel, channelCount: Int(inputFormat.channelCount))
        let outputChannels: AVAudioChannelCount = selected == nil ? inputFormat.channelCount : 1
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | outputChannels) else {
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
        converter.channelMap = selected.map { [NSNumber(value: $0)] }
            ?? (0..<inputFormat.channelCount).map { NSNumber(value: $0) }
        file = try AVAudioFile(forWriting: url, settings: format.settings,
                              commonFormat: .pcmFormatInt16, interleaved: true)
    }

    func append(_ buffer: AVAudioPCMBuffer) throws {
        guard file != nil else { throw TranscriptionError.audioConversionFailed }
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
        flushLiveSamples()
        file = nil
        return RecordedAudio(url: url, samples: mixedSamples())
    }

    func closeAfterFailure() -> RecordedAudio {
        flushLiveSamples()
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
            if onSamples != nil {
                let range = start..<channels[0].count
                let mono = count == 1 ? Array(channels[0][range]) : range.map { frame in
                    channels.reduce(Float.zero) { $0 + $1[frame] } / Float(count)
                }
                pendingLiveSamples += mono
                if pendingLiveSamples.count >= Self.liveBlockSize { flushLiveSamples() }
            }
        }
    }

    private func flushLiveSamples() {
        guard !pendingLiveSamples.isEmpty else { return }
        onSamples?(pendingLiveSamples)
        pendingLiveSamples.removeAll(keepingCapacity: true)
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

final class PCMRecordingSession: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let captureSession = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.opensuperwhisper.pcm", qos: .userInitiated)
    private let url: URL
    private var writer: PCMRecordingWriter?
    private var failure: Error?
    private var runtimeErrorObserver: NSObjectProtocol?
    private let onFailure: (Error) -> Void
    private let channel: Int?
    private let onSamples: (([Float]) -> Void)?

    init(url: URL, deviceID: String, channel: Int? = nil,
         onSamples: (([Float]) -> Void)? = nil, onFailure: @escaping (Error) -> Void = { _ in }) throws {
        self.url = url
        self.channel = channel
        self.onSamples = onSamples
        self.onFailure = onFailure
        super.init()
        guard let device = AVCaptureDevice(uniqueID: deviceID) else {
            throw NSError(domain: "PCMRecordingSession", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "The selected microphone is unavailable."])
        }
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }
        guard captureSession.canAddInput(input) else { throw TranscriptionError.audioConversionFailed }
        captureSession.addInput(input)
        guard captureSession.canAddOutput(output) else { throw TranscriptionError.audioConversionFailed }
        captureSession.addOutput(output)
        output.setSampleBufferDelegate(self, queue: queue)
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionRuntimeError, object: captureSession, queue: nil
        ) { [weak self] notification in
            guard let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error else { return }
            self?.queue.async { [weak self] in self?.recordFailure(error) }
        }
    }

    deinit {
        if let runtimeErrorObserver { NotificationCenter.default.removeObserver(runtimeErrorObserver) }
    }

    static func pcmBuffer(from sampleBuffer: CMSampleBuffer) throws -> AVAudioPCMBuffer {
        let count = CMSampleBufferGetNumSamples(sampleBuffer)
        guard count > 0, count <= Int(Int32.max),
              let description = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            throw TranscriptionError.audioConversionFailed
        }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
            throw TranscriptionError.audioConversionFailed
        }
        buffer.frameLength = AVAudioFrameCount(count)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(count), into: buffer.mutableAudioBufferList
        )
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return buffer
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard failure == nil else { return }
        do {
            let buffer = try Self.pcmBuffer(from: sampleBuffer)
            if writer == nil {
                writer = try PCMRecordingWriter(url: url, inputFormat: buffer.format, channel: channel,
                                                onSamples: onSamples)
            }
            try writer?.append(buffer)
        } catch {
            recordFailure(error)
        }
    }

    // Releasing a session whose engine is still running or still has the tap
    // installed lets the IO unit's HAL property listener fire into the
    // deallocated engine (AVAudioIOUnit::IOUnitPropertyListener crash), so
    // tear the engine down deterministically before it is released. Both
    // calls are no-ops when cancel()/finish() already ran.
    deinit {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
    }

    private func recordFailure(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        onFailure(error)
    }

    func start() throws {
        captureSession.startRunning()
        guard captureSession.isRunning else {
            throw queue.sync { failure ?? TranscriptionError.audioConversionFailed }
        }
    }

    func cancel() {
        captureSession.stopRunning()
        queue.sync { writer = nil }
    }

    func finish() throws -> RecordedAudio {
        captureSession.stopRunning()
        return try queue.sync {
            guard let writer else {
                if let failure { throw failure }
                return RecordedAudio(url: url, samples: [])
            }
            do {
                if let failure { throw failure }
                return try writer.finish()
            } catch {
                throw RecordingCaptureError(audio: writer.closeAfterFailure(), underlying: error)
            }
        }
    }
}
