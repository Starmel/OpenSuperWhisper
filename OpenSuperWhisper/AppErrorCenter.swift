import Foundation

@MainActor
final class AppErrorCenter: ObservableObject {
    struct Issue: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }
    static let shared = AppErrorCenter()
    @Published var issue: Issue?
    /// Recording could not start because microphone access is off. Shown as a
    /// dedicated prompt (with a shortcut to System Settings) instead of a
    /// generic error alert; it dismisses itself once access is granted.
    @Published var needsMicrophoneAccess = false

    func reportMicrophoneAccessNeeded() {
        needsMicrophoneAccess = true
    }

    func report(_ title: String, error: Error) {
        report(title, message: error.localizedDescription)
    }

    func report(_ title: String, message: String) {
        issue = Issue(title: title, message: message)
    }
}

struct RecordingStartFailure {
    let sessionID: UUID
    let message: String
    var needsMicrophoneAccess = false
}
