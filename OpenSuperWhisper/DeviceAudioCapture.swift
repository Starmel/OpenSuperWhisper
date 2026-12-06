import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Records from one specific CoreAudio input device straight to a 16 kHz,
/// 16-bit WAV file.
///
/// Unlike `AVAudioRecorder`, which always records from the *system default*
/// input, this binds the capture unit to an explicit device. That means picking
/// a microphone takes effect immediately (no app restart), and recording never
/// has to touch the user's system-wide default input.
final class DeviceAudioCapture {
    static let outputSampleRate: Double = 16000

    let url: URL
    let channelCount: AVAudioChannelCount

    private let engine: AVAudioEngine
    private let writer: Writer
    private let deviceID: AudioDeviceID?
    /// Serializes stop() with restarts after a configuration change.
    private let controlQueue = DispatchQueue(label: "com.opensuperwhisper.capture")
    private var isStopped = false
    private var configObserver: NSObjectProtocol?

    /// Seconds of audio written to the file so far.
    var duration: TimeInterval { writer.duration }

    init(deviceID: AudioDeviceID?, url: URL) throws {
        let engine = AVAudioEngine()
        try Self.select(deviceID, on: engine)

        // The hardware-side format of the (now selected) device.
        let deviceFormat = engine.inputNode.inputFormat(forBus: 0)
        guard deviceFormat.sampleRate > 0, deviceFormat.channelCount > 0 else {
            throw CaptureError.invalidDeviceFormat
        }

        let channels = deviceFormat.channelCount
        var fileSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: Self.outputSampleRate,
            AVNumberOfChannelsKey: Int(channels),
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        if channels > 2 {
            let layout = Self.layout(channels: channels)
            fileSettings[AVChannelLayoutKey] = Data(
                bytes: layout.layout,
                count: MemoryLayout<AudioChannelLayout>.size
            )
        }

        let file = try AVAudioFile(
            forWriting: url,
            settings: fileSettings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        self.url = url
        self.channelCount = channels
        self.engine = engine
        self.deviceID = deviceID
        self.writer = Writer(file: file)

        try startEngine()

        // Another app changing the device's sample rate (Pro Tools, Discord),
        // or the device going away, stops the engine. Restart on the new
        // format and keep writing to the same file, so only the moment of the
        // switch is lost instead of the rest of the dictation.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.controlQueue.async { self?.restartAfterConfigurationChange() }
        }
    }

    deinit {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
    }

    /// Taps the input in the device's current format (resampled to 16 kHz
    /// while writing) and starts the engine. All channels are kept; the
    /// transcription engine already drops silent ones and mixes the rest.
    private func startEngine() throws {
        let input = engine.inputNode
        // Read the format right before tapping: a tap whose format differs
        // from the hardware's fails AVAudioEngine's format check.
        let deviceFormat = input.inputFormat(forBus: 0)
        guard deviceFormat.sampleRate > 0, deviceFormat.channelCount == channelCount else {
            throw CaptureError.invalidDeviceFormat
        }
        let tapFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: deviceFormat.sampleRate,
            interleaved: false,
            channelLayout: Self.layout(channels: channelCount)
        )
        guard let converter = AVAudioConverter(from: tapFormat, to: writer.outputFormat) else {
            throw CaptureError.cannotConvert
        }
        writer.setConverter(converter)

        let writer = self.writer
        input.installTap(onBus: 0, bufferSize: 4096, format: tapFormat) { buffer, _ in
            writer.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
    }

    private func restartAfterConfigurationChange() {
        guard !isStopped else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        do {
            try Self.select(deviceID, on: engine)
            try startEngine()
            print("DeviceAudioCapture: restarted after an audio configuration change")
        } catch {
            // The device is gone or can't be used as before (e.g. its channel
            // count changed). Keep what was recorded; stopping the recording
            // will close the file as usual.
            print("DeviceAudioCapture: could not restart after a configuration change: \(error)")
        }
    }

    /// Stops capturing and closes the file. Safe to call more than once.
    func stop() {
        controlQueue.sync {
            isStopped = true
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            writer.close()
        }
    }

    private static func select(_ deviceID: AudioDeviceID?, on engine: AVAudioEngine) throws {
        guard let deviceID else { return }
        guard let unit = engine.inputNode.audioUnit else {
            throw CaptureError.noAudioUnit
        }
        var device = deviceID
        let status = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &device,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else {
            throw CaptureError.cannotSelectDevice(status)
        }
    }

    private static func layout(channels: AVAudioChannelCount) -> AVAudioChannelLayout {
        AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))!
    }

    enum CaptureError: Error {
        case noAudioUnit
        case cannotSelectDevice(OSStatus)
        case invalidDeviceFormat
        case cannotConvert
    }

    private final class Writer {
        private let lock = NSLock()
        private var file: AVAudioFile?
        private var converter: AVAudioConverter?
        let outputFormat: AVAudioFormat
        private var framesWritten: AVAudioFramePosition = 0

        init(file: AVAudioFile) {
            self.file = file
            self.outputFormat = file.processingFormat
        }

        /// Replaced when the engine restarts with a new input format.
        func setConverter(_ converter: AVAudioConverter) {
            lock.lock()
            defer { lock.unlock() }
            self.converter = converter
        }

        var duration: TimeInterval {
            lock.lock()
            defer { lock.unlock() }
            return Double(framesWritten) / outputFormat.sampleRate
        }

        func append(_ buffer: AVAudioPCMBuffer) {
            lock.lock()
            defer { lock.unlock() }
            guard let file, let converter, buffer.frameLength > 0,
                  buffer.format.sampleRate == converter.inputFormat.sampleRate else { return }

            let ratio = outputFormat.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }

            var supplied = false
            var error: NSError?
            converter.convert(to: output, error: &error) { _, status in
                if supplied {
                    // .noDataNow (not .endOfStream) keeps resampler state
                    // across buffers so there are no clicks at boundaries.
                    status.pointee = .noDataNow
                    return nil
                }
                supplied = true
                status.pointee = .haveData
                return buffer
            }

            if let error {
                print("DeviceAudioCapture: conversion failed: \(error)")
                return
            }
            guard output.frameLength > 0 else { return }

            do {
                try file.write(from: output)
                framesWritten += AVAudioFramePosition(output.frameLength)
            } catch {
                print("DeviceAudioCapture: write failed: \(error)")
            }
        }

        func close() {
            lock.lock()
            defer { lock.unlock() }
            // Releasing the AVAudioFile finalizes the WAV header.
            file = nil
        }
    }
}
