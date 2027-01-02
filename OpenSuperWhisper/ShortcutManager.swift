import AppKit
import Combine
import ApplicationServices
import Carbon
import Cocoa
import Foundation
import KeyboardShortcuts
import SwiftUI

extension KeyboardShortcuts.Name {
    static let toggleRecord = Self("toggleRecord", initial: .init(.backtick, modifiers: .option))
    static let escape = Self("escape", initial: .init(.escape))
}

@MainActor
class ShortcutManager {
    static let shared = ShortcutManager()

    private var triggerPermissions: PermissionsManager?
    private var permissionSubscription: AnyCancellable?
    private var activeVm: IndicatorViewModel?
    private var holdWorkItem: DispatchWorkItem?
    private let holdThreshold: TimeInterval = 0.3
    private var holdMode = false
    private var useModifierOnlyHotkey = false
    private var useMouseButtonHotkey = false
    /// True while the trigger press that started the current session is held.
    private var pressStartedSession = false
    /// Hold-only mode: the press has not been held long enough yet to count.
    /// Audio is already being captured (so no speech is lost), but the
    /// indicator and the start sound wait for the confirmation.
    private var awaitingHoldConfirmation = false

    init(registerShortcuts: Bool = true) {
        guard registerShortcuts else { return }
        print("ShortcutManager init")

        setupKeyboardShortcuts()
        setupRecordingTrigger()
        let permissions = PermissionsManager()
        triggerPermissions = permissions
        observeTriggerPermissions(permissions.$isAccessibilityPermissionGranted
            .combineLatest(permissions.$isInputMonitoringPermissionGranted)
            .map { ($0 ? 1 : 0) | ($1 ? 2 : 0) }
            .eraseToAnyPublisher()) { [weak self] in self?.setupRecordingTrigger() }
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(hotkeySettingsChanged),
            name: .hotkeySettingsChanged,
            object: nil
        )
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(indicatorWindowDidHide),
            name: .indicatorWindowDidHide,
            object: nil
        )

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(externalToggleRequested(_:)),
            name: Notification.Name("com.haelyra.ecc-focus-queue.osw.toggleRecord"),
            object: nil
        )
    }
    
    func observeTriggerPermissions(_ publisher: AnyPublisher<Int, Never>, reconfigure: @escaping () -> Void) {
        permissionSubscription = publisher
            .removeDuplicates()
            .dropFirst()
            .sink { _ in reconfigure() }
    }

    @objc private func indicatorWindowDidHide() {
        activeVm = nil
        holdMode = false
        awaitingHoldConfirmation = false
    }
    
    @objc private func hotkeySettingsChanged() {
        setupRecordingTrigger()
    }

    /// Lets companion apps (e.g. ECC Focus Queue) toggle recording without
    /// simulating keystrokes. Runs the same path as the hotkey.
    @objc private func externalToggleRequested(_ notification: Notification) {
        Task { @MainActor in self.handleKeyDown() }
    }
    
    private func setupKeyboardShortcuts() {
        KeyboardShortcuts.onKeyDown(for: .toggleRecord) { [weak self] in
            self?.handleKeyDown()
        }

        KeyboardShortcuts.onKeyUp(for: .toggleRecord) { [weak self] in
            self?.handleKeyUp()
        }

        KeyboardShortcuts.onKeyUp(for: .escape) { [weak self] in
            Task { @MainActor in
                self?.handleEscape()
            }
        }
        KeyboardShortcuts.disable(.escape)
    }
    
    func handleEscape() {
        if IndicatorWindowManager.shared.requestCancel() {
            activeVm = nil
        }
    }

    private func setupRecordingTrigger() {
        let modifierKey = ModifierKey(rawValue: AppPreferences.shared.modifierOnlyHotkey) ?? .none
        let mouseButton = MouseButton(rawValue: AppPreferences.shared.mouseButtonHotkey) ?? .none

        // The three trigger modes are mutually exclusive. Tear all of them down
        // first, then enable exactly one. A configured mouse button takes priority
        // over a modifier key, which takes priority over the regular shortcut.
        ModifierKeyMonitor.shared.stop()
        MouseButtonMonitor.shared.stop()

        if mouseButton != .none {
            useMouseButtonHotkey = true
            useModifierOnlyHotkey = false
            KeyboardShortcuts.disable(.toggleRecord)

            MouseButtonMonitor.shared.onButtonDown = { [weak self] in
                self?.handleKeyDown()
            }

            MouseButtonMonitor.shared.onButtonUp = { [weak self] in
                self?.handleKeyUp()
            }

            if MouseButtonMonitor.shared.start(mouseButton: mouseButton) {
                print("ShortcutManager: Using mouse-button hotkey: \(mouseButton.displayName)")
            } else {
                // No event tap (permission missing): keep the regular shortcut
                // working instead of leaving the app without any trigger.
                useMouseButtonHotkey = false
                KeyboardShortcuts.enable(.toggleRecord)
            }
        } else if modifierKey != .none {
            useMouseButtonHotkey = false
            useModifierOnlyHotkey = true
            KeyboardShortcuts.disable(.toggleRecord)

            ModifierKeyMonitor.shared.onKeyDown = { [weak self] in
                self?.handleKeyDown()
            }

            ModifierKeyMonitor.shared.onKeyUp = { [weak self] in
                self?.handleKeyUp()
            }

            ModifierKeyMonitor.shared.onChord = { [weak self] in
                self?.handleChord()
            }

            if ModifierKeyMonitor.shared.start(modifierKey: modifierKey) {
                print("ShortcutManager: Using modifier-only hotkey: \(modifierKey.displayName)")
            } else {
                useModifierOnlyHotkey = false
                KeyboardShortcuts.enable(.toggleRecord)
            }
        } else {
            useMouseButtonHotkey = false
            useModifierOnlyHotkey = false
            KeyboardShortcuts.enable(.toggleRecord)
            print("ShortcutManager: Using regular keyboard shortcut")
        }
    }
    
    /// The modifier turned out to be part of a keyboard shortcut (⌘C): drop
    /// the recording this very press has just started.
    private func handleChord() {
        guard pressStartedSession else { return }
        pressStartedSession = false
        awaitingHoldConfirmation = false
        holdWorkItem?.cancel()
        holdWorkItem = nil
        holdMode = false
        IndicatorWindowManager.shared.stopForce()
        activeVm = nil
    }

    private func handleKeyDown() {
        holdWorkItem?.cancel()
        holdMode = false
        pressStartedSession = false
        awaitingHoldConfirmation = false
        
        let session = RecordingSessionController.shared
        if session.hasSession {
            session.requestStop()
            return
        }
        // A finished session whose indicator is still animating out must not
        // swallow the hotkey: prepare() takes the window over for the new one.
        guard activeVm == nil || IndicatorWindowManager.shared.isHiding else { return }
        let vm = IndicatorWindowManager.shared.prepare()
        activeVm = vm
        let holdOnly = AppPreferences.shared.holdToRecord && AppPreferences.shared.strictHoldToRecord
        vm.startRecording(playStartSound: !holdOnly)
        pressStartedSession = true
        let cursorPosition = FocusUtils.getCurrentCursorPosition()
        let presentIndicator = {
            Task { @MainActor in
                let anchorPoint = await Self.resolveAnchorPoint(timeoutNanoseconds: 150_000_000)
                let point = FocusUtils.chooseIndicatorPoint(resolvedInputAnchor: anchorPoint, cursorPosition: cursorPosition)
                IndicatorWindowManager.shared.presentWindow(for: vm, nearPoint: point)
            }
        }
        if holdOnly {
            // An accidental tap must leave no trace: nothing is shown or
            // played until the trigger has stayed down for the threshold.
            // The release always ends the recording.
            holdMode = session.isCapturing
            awaitingHoldConfirmation = true
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, self.awaitingHoldConfirmation, self.activeVm === vm else { return }
                self.awaitingHoldConfirmation = false
                AudioRecorder.shared.playStartSound()
                _ = presentIndicator()
            }
            holdWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + holdThreshold, execute: workItem)
            return
        }
        _ = presentIndicator()
        if AppPreferences.shared.holdToRecord && session.isCapturing {
            // A press held past the threshold is push-to-talk; a shorter
            // tap toggles the recording on until the next press.
            let workItem = DispatchWorkItem { [weak self] in self?.holdMode = true }
            holdWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + holdThreshold, execute: workItem)
        }
    }

    /// Resolves the input anchor without letting a slow focused app delay the
    /// indicator: whichever finishes first wins — the AX resolution or the
    /// deadline. On timeout the caller falls back to the mouse position; the
    /// late AX result is simply discarded.
    private static func resolveAnchorPoint(timeoutNanoseconds: UInt64) async -> NSPoint? {
        await withCheckedContinuation { (continuation: CheckedContinuation<NSPoint?, Never>) in
            let gate = AnchorGate(continuation)
            Task.detached {
                let point = FocusUtils.getInputAnchorPoint()
                await gate.resume(point)
            }
            Task.detached {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                await gate.resume(nil)
            }
        }
    }
    
    private actor AnchorGate {
        private var continuation: CheckedContinuation<NSPoint?, Never>?
        
        init(_ continuation: CheckedContinuation<NSPoint?, Never>) {
            self.continuation = continuation
        }
        
        func resume(_ value: NSPoint?) {
            continuation?.resume(returning: value)
            continuation = nil
        }
    }
    
    private func handleKeyUp() {
        holdWorkItem?.cancel()
        holdWorkItem = nil
        pressStartedSession = false
        
        if awaitingHoldConfirmation {
            // Released before the hold was confirmed: an accidental tap.
            awaitingHoldConfirmation = false
            holdMode = false
            IndicatorWindowManager.shared.stopForce()
            activeVm = nil
            return
        }
        
        let holdToRecordEnabled = AppPreferences.shared.holdToRecord
        
        Task { @MainActor in
            if Self.shouldStopOnRelease(holdToRecord: holdToRecordEnabled,
                                        holdMode: self.holdMode,
                                        hasActiveIndicator: self.activeVm != nil) {
                IndicatorWindowManager.shared.stopRecording()
            }
            self.holdMode = false
        }
    }

    /// `holdMode` is set once a press counts as "held": after the hold
    /// threshold by default, or immediately in strict mode.
    nonisolated static func shouldStopOnRelease(holdToRecord: Bool, holdMode: Bool, hasActiveIndicator: Bool) -> Bool {
        holdToRecord && holdMode && hasActiveIndicator
    }
}
