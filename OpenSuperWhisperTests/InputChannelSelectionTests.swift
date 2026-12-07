import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

final class InputChannelSelectionTests: XCTestCase {
    private let rate = 48000.0
    private let duration = 1.5

    /// Each channel carries its own tone and level, so a wrong or mixed
    /// channel is unmistakable.
    private func sample(channel: Int, frame: Int) -> Float {
        let time = Double(frame) / rate
        return Float(0.1 * Double(channel + 1) * sin(time * Double(300 + channel * 211) * 2 * .pi))
    }

    private func record(channelCount: Int, select: Int?, only source: Int? = nil) throws -> (audio: RecordedAudio, fileChannels: Int) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("channel-\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let layout = try XCTUnwrap(AVAudioChannelLayout(
            layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channelCount)))
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                                interleaved: false, channelLayout: layout))
        let writer = try PCMRecordingWriter(url: url, inputFormat: format, channel: select)
        let frameCount = Int(rate * duration)
        var offset = 0
        while offset < frameCount {
            let count = min(4096, frameCount - offset)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = AVAudioFrameCount(count)
            for channel in 0..<channelCount {
                for frame in 0..<count {
                    buffer.floatChannelData![channel][frame] = sample(channel: source ?? channel, frame: offset + frame)
                }
            }
            try writer.append(buffer)
            offset += count
        }
        let audio = try writer.finish()
        let file = try AVAudioFile(forReading: url)
        return (audio, Int(file.fileFormat.channelCount))
    }

    private func maxDifference(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).map { abs($0 - $1) }.max() ?? 0
    }

    func testSelectedChannelIsRecordedAloneAsMono() throws {
        for selected in [0, 2, 3] {
            let picked = try record(channelCount: 4, select: selected)
            // Reference: a mono device that carries only that channel's signal.
            let reference = try record(channelCount: 1, select: nil, only: selected)

            XCTAssertEqual(picked.fileChannels, 1, "The saved file must contain only the chosen channel")
            XCTAssertEqual(picked.audio.samples.count, reference.audio.samples.count)
            XCTAssertLessThanOrEqual(maxDifference(picked.audio.samples, reference.audio.samples), 2 / 32768,
                                     "Channel \(selected) must be recorded exactly, without the others")
        }
    }

    func testSelectedChannelDiffersFromTheMix() throws {
        let picked = try record(channelCount: 4, select: 1)
        let mixed = try record(channelCount: 4, select: nil)
        XCTAssertEqual(mixed.fileChannels, 4)
        XCTAssertGreaterThan(maxDifference(picked.audio.samples, mixed.audio.samples), 0.01)
    }

    func testUnavailableChannelFallsBackToAllChannels() throws {
        let mixed = try record(channelCount: 2, select: nil)
        for stale in [2, 7, -1] {
            let fallback = try record(channelCount: 2, select: stale)
            XCTAssertEqual(fallback.fileChannels, 2)
            XCTAssertEqual(fallback.audio.samples, mixed.audio.samples)
        }
        // A mono device has nothing to choose from.
        XCTAssertEqual(try record(channelCount: 1, select: 0).fileChannels, 1)
    }

    func testValidChannel() {
        XCTAssertEqual(MicrophoneService.validChannel(3, channelCount: 8), 3)
        XCTAssertEqual(MicrophoneService.validChannel(0, channelCount: 2), 0)
        XCTAssertNil(MicrophoneService.validChannel(nil, channelCount: 8))
        XCTAssertNil(MicrophoneService.validChannel(8, channelCount: 8))
        XCTAssertNil(MicrophoneService.validChannel(-1, channelCount: 8))
        XCTAssertNil(MicrophoneService.validChannel(0, channelCount: 1))
    }

    func testChannelNames() {
        XCTAssertEqual(MicrophoneService.channelName(index: 0, deviceName: nil), "Channel 1")
        XCTAssertEqual(MicrophoneService.channelName(index: 4, deviceName: "  "), "Channel 5")
        XCTAssertEqual(MicrophoneService.channelName(index: 1, deviceName: "2"), "Channel 2")
        XCTAssertEqual(MicrophoneService.channelName(index: 1, deviceName: "Mic/Line 2"), "2 – Mic/Line 2")
    }

    func testChannelChoiceIsStoredPerDevice() {
        let first = "test-device-\(UUID())"
        let second = "test-device-\(UUID())"
        let prefs = AppPreferences.shared
        defer {
            prefs.setInputChannel(nil, forDevice: first)
            prefs.setInputChannel(nil, forDevice: second)
        }
        XCTAssertNil(prefs.inputChannel(forDevice: first))
        prefs.setInputChannel(5, forDevice: first)
        prefs.setInputChannel(0, forDevice: second)
        XCTAssertEqual(prefs.inputChannel(forDevice: first), 5)
        XCTAssertEqual(prefs.inputChannel(forDevice: second), 0)
        prefs.setInputChannel(nil, forDevice: first)
        XCTAssertNil(prefs.inputChannel(forDevice: first))
        XCTAssertEqual(prefs.inputChannel(forDevice: second), 0)
    }

    /// Renders the microphone menu with a fake multichannel interface, for
    /// reviewing the UI without the hardware:
    /// TEST_RUNNER_OSW_UI_REVIEW_DIRECTORY=/some/dir xcodebuild test ...
    @MainActor
    func testRenderMicrophoneMenuForReview() throws {
        guard let directory = ProcessInfo.processInfo.environment["OSW_UI_REVIEW_DIRECTORY"] else {
            throw XCTSkip("Set OSW_UI_REVIEW_DIRECTORY to render the microphone menu")
        }
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let builtIn = MicrophoneService.AudioDevice(id: "builtin", name: "MacBook Pro Microphone", manufacturer: "Apple", isBuiltIn: true)
        let interface = MicrophoneService.AudioDevice(id: "scarlett", name: "Scarlett 18i8 USB", manufacturer: "Focusrite", isBuiltIn: false)
        let names = ["Mic/Line 1", "Mic/Line 2", "Mic/Line 3", "Mic/Line 4", nil, nil, "S/PDIF L", "S/PDIF R"]
        let channels = names.enumerated().map {
            MicrophoneService.InputChannel(index: $0.offset, name: MicrophoneService.channelName(index: $0.offset, deviceName: $0.element))
        }
        let cases: [(String, String, [MicrophoneService.InputChannel], Int?)] = [
            ("multichannel-all", "scarlett", channels, nil),
            ("multichannel-channel-2", "scarlett", channels, 1),
            ("stereo-device", "scarlett", Array(channels.prefix(2)), 0),
            ("mono-device", "builtin", [], nil),
        ]
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for (name, current, channels, selected) in cases {
                let menu = MicrophonePickerMenu(
                    builtInMicrophones: [builtIn], externalMicrophones: [interface],
                    currentMicrophoneID: current, channels: channels, selectedChannel: selected,
                    onSelectMicrophone: { _ in }, onSelectChannel: { _ in }
                )
                .background(Color(nsColor: .windowBackgroundColor))
                let host = NSHostingView(rootView: menu)
                host.appearance = NSAppearance(named: appearance)
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: appearance)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                let suffix = appearance == .darkAqua ? "dark" : "light"
                try png.write(to: output.appendingPathComponent("\(name)-\(suffix).png"))
            }
        }
    }
}
