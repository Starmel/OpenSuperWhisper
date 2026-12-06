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
    /// One instance for the whole app, so the main window and Settings don't
    /// each run their own observers and polling.
    static let shared = PermissionsManager()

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
    /// A check requested while one is in flight runs once that one finishes,
    /// since the in-flight result may predate the change.
    private var needsRecheck = false
    /// Set once the AX trust list has changed while the app runs; from then on
    /// AXIsProcessTrusted() may be stale (see `isAccessibilityTrusted`).
    private var accessibilityListChanged = false

    private static let systemSettingsBundleIDs: Set<String> = [
        "com.apple.systempreferences", "com.apple.Settings",
    ]
    /// Polling runs only while one of our windows is key, or while System
    /// Settings is frontmost with one of our windows open; never when idle.
    private static let activePollInterval: TimeInterval = 1.0
    private static let systemSettingsPollInterval: TimeInterval = 0.3

    private var permissionCheckTimer: Timer?
    private var permissionCheckInterval: TimeInterval?
    private var windowObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    /// Polling is paused for the whole indicator session (prepare → hidden):
    /// every millisecond of the main runloop there belongs to the animation.
    private var isIndicatorSessionActive = false

    private init() {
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

        // Check right away when the app or one of its windows comes forward
        // (typically back from System Settings), then re-pick the polling mode.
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
            self?.checkAllPermissions()
            self?.updatePolling()
        })

        // Which app is frontmost decides whether the System Settings fast
        // polling runs.
        workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.updatePolling()
        })

        // Posted whenever the AX trust list changes. tccd may not have committed
        // the change yet, so check now and again shortly after.
        distributedObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: .main
        ) { [weak self] _ in
            self?.accessibilityListChanged = true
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
        // Nothing may publish during the indicator animation; the indicator's
        // hide handler checks again.
        guard !isIndicatorSessionActive else { return }
        guard !isCheckInFlight else {
            needsRecheck = true
            return
        }
        isCheckInFlight = true
        needsRecheck = false
        let listChanged = accessibilityListChanged
        let lastAccessibility = isAccessibilityPermissionGranted

        checkQueue.async { [weak self] in
            let microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            let accessibility = PermissionsManager.isAccessibilityTrusted(
                listChanged: listChanged, fallback: lastAccessibility)
            let inputMonitoring = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted

            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isCheckInFlight = false
                // Publish only changes, so polling doesn't re-render views.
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

    /// AXIsProcessTrusted() reads a per-process cache that is refreshed when
    /// the trust list changes, but before tccd commits the change, so after a
    /// grant it can report "not trusted" until the app restarts. Until the list
    /// has changed in this process the cache is accurate and is used as is.
    /// After a change, a "not trusted" answer is confirmed with a real AX
    /// request, which is checked against the current grant. Must not run on
    /// the main thread.
    private static func isAccessibilityTrusted(listChanged: Bool, fallback: Bool) -> Bool {
        let cached = AXIsProcessTrusted()
        if cached || !listChanged { return cached }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.25)
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(
            systemWide, kAXFocusedApplicationAttribute as CFString, &value) {
        case .apiDisabled:
            return false
        case .success, .noValue, .attributeUnsupported:
            return true
        default:
            // Timeout (e.g. a hung frontmost app) says nothing about trust.
            return fallback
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
        checkAllPermissions()
    }

    func checkInputMonitoringPermission() {
        checkQueue.async { [weak self] in
            let granted = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
            DispatchQueue.main.async {
                self?.isInputMonitoringPermissionGranted = granted
            }
        }
    }

    // The request methods are called from buttons on the main thread; their
    // TCC queries run on checkQueue so a tap never blocks the UI.

    func requestAccessibilityPermissionOrOpenSystemPreferences() {
        let listChanged = accessibilityListChanged
        let fallback = isAccessibilityPermissionGranted
        checkQueue.async { [weak self] in
            let granted = PermissionsManager.isAccessibilityTrusted(listChanged: listChanged, fallback: fallback)
            DispatchQueue.main.async {
                guard let self = self else { return }
                if granted {
                    self.isAccessibilityPermissionGranted = true
                } else {
                    self.openSystemPreferences(for: .accessibility)
                }
            }
        }
    }

    /// Shows the system Input Monitoring prompt if it hasn't been decided yet,
    /// otherwise opens System Settings so the user can grant it manually.
    func requestInputMonitoringPermissionOrOpenSystemPreferences() {
        checkQueue.async { [weak self] in
            switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
            case kIOHIDAccessTypeGranted:
                DispatchQueue.main.async { self?.isInputMonitoringPermissionGranted = true }
            case kIOHIDAccessTypeUnknown:
                let granted = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
                DispatchQueue.main.async { self?.isInputMonitoringPermissionGranted = granted }
            default:
                self?.openSystemPreferences(for: .inputMonitoring)
            }
        }
    }

    func requestMicrophonePermissionOrOpenSystemPreferences() {
        checkQueue.async { [weak self] in
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    DispatchQueue.main.async { self?.isMicrophonePermissionGranted = granted }
                }
            case .authorized:
                DispatchQueue.main.async { self?.isMicrophonePermissionGranted = true }
            default:
                self?.openSystemPreferences(for: .microphone)
            }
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
