import AppKit
import AVFoundation
import SwiftUI

/// Friendly prompt shown when a recording could not start because microphone
/// access is off. It closes by itself as soon as access is granted.
struct MicrophoneAccessView: View {
    @ObservedObject private var errors = AppErrorCenter.shared

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "mic.fill")
                .font(.system(size: 34))
                .foregroundColor(.accentColor)
                .padding(.bottom, 2)

            Text("Microphone access needed")
                .font(.headline)

            Text("Allow microphone access to start dictating.")
                .font(.callout)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Button(action: enableAccess) {
                Text("Open System Settings")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .padding(.top, 4)

            Button("Not Now") {
                errors.needsMicrophoneAccess = false
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
            .keyboardShortcut(.cancelAction)
        }
        .padding(24)
        .frame(width: 340)
        .task {
            // The status query is a synchronous XPC round-trip: keep it off
            // the main thread.
            while !Task.isCancelled {
                let granted = await Task.detached {
                    AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                }.value
                if granted {
                    errors.needsMicrophoneAccess = false
                    return
                }
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
        }
    }

    private func enableAccess() {
        // Never asked yet: the system prompt is one click, no Settings trip.
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            return
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
}
