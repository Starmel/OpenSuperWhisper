import AVFoundation
import AppKit
import Foundation
import IOKit.hid

enum Permission {
    case microphone
    case accessibility
    case inputMonitoring
}

class PermissionsManager: ObservableObject {
    @Published var isMicrophonePermissionGranted = false
    @Published var isAccessibilityPermissionGranted = false
    @Published var isInputMonitoringPermissionGranted = false
    /// False until the first async TCC check completes; the UI must not show
    /// "permission missing" warnings while the actual status is still unknown,
    /// otherwise they flash on every settings screen open.
    @Published private(set) var hasCompletedInitialCheck = false

    // TCC status queries (AVCaptureDevice.authorizationStatus, IOHIDCheckAccess)
    // are synchronous XPC round-trips to tccd taking 40-100 ms — they must
    // never run on the main thread (traces showed them dropping animation
    // frames every second while the polling timer was active).
    private let checkQueue = DispatchQueue(label: "com.opensuperwhisper.permissions", qos: .utility)
    private var isCheckInFlight = false
    /// Set when a check is requested while one is in flight: the in-flight
    /// result may predate the change that triggered the request, so one more
    /// check runs as soon as it finishes instead of the request being dropped.
    private var needsRecheck = false

    private static let systemSettingsBundleIDs: Set<String> = [
        "com.apple.systempreferences", "com.apple.Settings",
    ]
    /// While one of our windows is key: catches changes made by other means
    /// (e.g. `tccutil`) without the user leaving the app.
    private static let activePollInterval: TimeInterval = 1.0
    /// While System Settings is frontmost and one of our windows is open, so a
    /// toggle shows up in the permissions UI almost at once. Bounded to that
    /// situation, so there is no polling at all when the app idles.
    private static let systemSettingsPollInterval: TimeInterval = 0.3

    private var permissionCheckTimer: Timer?
    private var permissionCheckInterval: TimeInterval?
    private var windowObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    /// Polling is paused for the whole indicator session (prepare → hidden):
    /// every millisecond of the main runloop there belongs to the animation.
    private var isIndicatorSessionActive = false

    init() {
        checkAllPermissions()
        setupObservers()
    }

    deinit {
        stopPermissionChecking()
        for observer in windowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        for observer in distributedObservers {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
    }

    private func setupObservers() {
        let center = NotificationCenter.default

        // Returning to the app (typically from System Settings) or focusing one
        // of its windows: re-check right away rather than on the next timer
        // tick, then pick the polling mode for the new state.
        let refreshNames: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.willCloseNotification,
        ]
        for name in refreshNames {
            windowObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self = self else { return }
                if note.name == NSApplication.didBecomeActiveNotification
                    || note.name == NSWindow.didBecomeKeyNotification {
                    self.checkAllPermissions()
                }
                // Key/visibility state settles after these notifications are
                // delivered (willClose fires before the window is gone).
                DispatchQueue.main.async { self.updatePolling() }
            })
        }

        windowObservers.append(center.addObserver(
            forName: .indicatorWindowWillShow, object: nil, queue: .main
        ) { [weak self] _ in
            self?.isIndicatorSessionActive = true
            self?.updatePolling()
        })
        windowObservers.append(center.addObserver(
            forName: .indicatorWindowDidHide, object: nil, queue: .main
        ) { [weak self] _ in
            self?.isIndicatorSessionActive = false
            self?.updatePolling()
        })

        // Which app is frontmost decides whether the System Settings fast
        // polling runs.
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.updatePolling()
        })

        // Posted system-wide whenever the Accessibility (AX trust) list changes.
        // tccd may not have committed the change yet when it arrives, so check
        // once now and once shortly after.
        distributedObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: .main
        ) { [weak self] _ in
            self?.checkAllPermissions()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.checkAllPermissions()
            }
        })

        updatePolling()
    }

    /// The polling interval the current state calls for, or nil for none.
    private func desiredPollInterval() -> TimeInterval? {
        if isIndicatorSessionActive { return nil }
        if NSApp.isActive && NSApp.keyWindow != nil {
            return Self.activePollInterval
        }
        if let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
           Self.systemSettingsBundleIDs.contains(frontmost),
           hasOpenAppWindow() {
            return Self.systemSettingsPollInterval
        }
        return nil
    }

    /// A regular window of ours (main or settings) is on screen — not the
    /// recording indicator panel.
    private func hasOpenAppWindow() -> Bool {
        NSApp.windows.contains { window in
            window.isVisible && !window.isMiniaturized && !(window is NSPanel)
                && window.styleMask.contains(.titled)
        }
    }

    private func updatePolling() {
        let interval = desiredPollInterval()
        guard interval != permissionCheckInterval else { return }
        stopPermissionChecking()
        guard let interval = interval else { return }
        permissionCheckInterval = interval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self = self, !self.isIndicatorSessionActive else { return }
            self.checkAllPermissions()
        }
        timer.tolerance = interval * 0.2
        RunLoop.main.add(timer, forMode: .common)
        permissionCheckTimer = timer
    }

    private func stopPermissionChecking() {
        permissionCheckTimer?.invalidate()
        permissionCheckTimer = nil
        permissionCheckInterval = nil
    }

    private func checkAllPermissions() {
        guard !isCheckInFlight else {
            needsRecheck = true
            return
        }
        isCheckInFlight = true
        needsRecheck = false

        checkQueue.async { [weak self] in
            let microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            let accessibility = PermissionsManager.isAccessibilityTrustedLive()
            let inputMonitoring = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted

            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isCheckInFlight = false
                // Publish only real changes: with fast polling, unconditional
                // assignments would re-render observing views several times a
                // second for nothing.
                if self.isMicrophonePermissionGranted != microphone {
                    self.isMicrophonePermissionGranted = microphone
                }
                if self.isAccessibilityPermissionGranted != accessibility {
                    self.isAccessibilityPermissionGranted = accessibility
                }
                if self.isInputMonitoringPermissionGranted != inputMonitoring {
                    self.isInputMonitoringPermissionGranted = inputMonitoring
                }
                if !self.hasCompletedInitialCheck {
                    self.hasCompletedInitialCheck = true
                }
                if self.needsRecheck {
                    self.checkAllPermissions()
                }
            }
        }
    }

    /// AXIsProcessTrusted() answers from a per-process cache that is refreshed
    /// when the `com.apple.accessibility.api` notification arrives. That
    /// notification is posted before tccd commits the change, so the refresh
    /// often reads the previous value, and the cache then stays wrong until the
    /// next change or an app restart: granting Accessibility while the app runs
    /// left the UI saying "not granted" indefinitely. A real AX request is
    /// checked against the current grant, so it picks up a grant within
    /// milliseconds. (Revoking may not apply to a running process at all; macOS
    /// says access lasts until the app quits.)
    static func isAccessibilityTrustedLive() -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.25)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(
            systemWide, kAXFocusedApplicationAttribute as CFString, &value)
        switch error {
        case .apiDisabled:
            return false
        case .success, .noValue, .attributeUnsupported:
            return true
        default:
            // Timeout or other failure says nothing about trust.
            return AXIsProcessTrusted()
        }
    }

    func checkMicrophonePermission() {
        checkQueue.async { [weak self] in
            let granted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            DispatchQueue.main.async {
                self?.isMicrophonePermissionGranted = granted
            }
        }
    }

    func checkAccessibilityPermission() {
        checkQueue.async { [weak self] in
            let granted = PermissionsManager.isAccessibilityTrustedLive()
            DispatchQueue.main.async {
                self?.isAccessibilityPermissionGranted = granted
            }
        }
    }

    func checkInputMonitoringPermission() {
        checkQueue.async { [weak self] in
            let granted = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
            DispatchQueue.main.async {
                self?.isInputMonitoringPermissionGranted = granted
            }
        }
    }

    func requestAccessibilityPermissionOrOpenSystemPreferences() {
        if Self.isAccessibilityTrustedLive() {
            isAccessibilityPermissionGranted = true
        } else {
            openSystemPreferences(for: .accessibility)
        }
    }

    /// Shows the system Input Monitoring prompt if it hasn't been decided yet,
    /// otherwise opens System Settings so the user can grant it manually.
    func requestInputMonitoringPermissionOrOpenSystemPreferences() {
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted:
            isInputMonitoringPermissionGranted = true
        case kIOHIDAccessTypeUnknown:
            let granted = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            DispatchQueue.main.async { [weak self] in
                self?.isInputMonitoringPermissionGranted = granted
            }
        default:
            openSystemPreferences(for: .inputMonitoring)
        }
    }

    func requestMicrophonePermissionOrOpenSystemPreferences() {

        let status = AVCaptureDevice.authorizationStatus(for: .audio)

        switch status {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    self?.isMicrophonePermissionGranted = granted
                }
            }
        case .authorized:
            self.isMicrophonePermissionGranted = true
        default:
            openSystemPreferences(for: .microphone)
        }
    }

    func openSystemPreferences(for permission: Permission) {
        let urlString: String
        switch permission {
        case .microphone:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case .accessibility:
            urlString =
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .inputMonitoring:
            urlString =
                "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        }

        if let url = URL(string: urlString) {
            DispatchQueue.main.async {
                NSWorkspace.shared.open(url)
            }
        }
    }
}
