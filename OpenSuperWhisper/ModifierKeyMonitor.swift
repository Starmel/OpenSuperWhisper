import AppKit
import Carbon
import Foundation

enum ModifierKey: String, CaseIterable, Identifiable, Codable {
    case none = "none"
    case leftCommand = "leftCommand"
    case rightCommand = "rightCommand"
    case leftOption = "leftOption"
    case rightOption = "rightOption"
    case leftShift = "leftShift"
    case rightShift = "rightShift"
    case leftControl = "leftControl"
    case rightControl = "rightControl"
    case fn = "fn"
    
    var id: String { rawValue }
    
    var displayName: String {
        switch self {
        case .none: return "None"
        case .leftCommand: return "Left ⌘ Command"
        case .rightCommand: return "Right ⌘ Command"
        case .leftOption: return "Left ⌥ Option"
        case .rightOption: return "Right ⌥ Option"
        case .leftShift: return "Left ⇧ Shift"
        case .rightShift: return "Right ⇧ Shift"
        case .leftControl: return "Left ⌃ Control"
        case .rightControl: return "Right ⌃ Control"
        case .fn: return "Fn"
        }
    }
    
    var shortSymbol: String {
        switch self {
        case .none: return ""
        case .leftCommand: return "⌘"
        case .rightCommand: return "⌘"
        case .leftOption: return "⌥"
        case .rightOption: return "⌥"
        case .leftShift: return "⇧"
        case .rightShift: return "⇧"
        case .leftControl: return "⌃"
        case .rightControl: return "⌃"
        case .fn: return "fn"
        }
    }
    
    var keyCode: UInt16 {
        switch self {
        case .none: return 0
        case .leftCommand: return 55
        case .rightCommand: return 54
        case .leftOption: return 58
        case .rightOption: return 61
        case .leftShift: return 56
        case .rightShift: return 60
        case .leftControl: return 59
        case .rightControl: return 62
        case .fn: return 63
        }
    }
    
    var modifierFlag: NSEvent.ModifierFlags {
        switch self {
        case .none: return []
        case .leftCommand, .rightCommand: return .command
        case .leftOption, .rightOption: return .option
        case .leftShift, .rightShift: return .shift
        case .leftControl, .rightControl: return .control
        case .fn: return .function
        }
    }
    
    var cgEventFlag: CGEventFlags {
        switch self {
        case .none: return []
        case .leftCommand, .rightCommand: return .maskCommand
        case .leftOption, .rightOption: return .maskAlternate
        case .leftShift, .rightShift: return .maskShift
        case .leftControl, .rightControl: return .maskControl
        case .fn: return .maskSecondaryFn
        }
    }
    
    var physicalEventFlag: CGEventFlags {
        let mask: Int32
        switch self {
        case .leftCommand: mask = NX_DEVICELCMDKEYMASK
        case .rightCommand: mask = NX_DEVICERCMDKEYMASK
        case .leftOption: mask = NX_DEVICELALTKEYMASK
        case .rightOption: mask = NX_DEVICERALTKEYMASK
        case .leftShift: mask = NX_DEVICELSHIFTKEYMASK
        case .rightShift: mask = NX_DEVICERSHIFTKEYMASK
        case .leftControl: mask = NX_DEVICELCTLKEYMASK
        case .rightControl: mask = NX_DEVICERCTLKEYMASK
        case .fn: return .maskSecondaryFn
        case .none: return []
        }
        return CGEventFlags(rawValue: UInt64(mask))
    }

    var isCommandOrOption: Bool {
        switch self {
        case .leftCommand, .rightCommand, .leftOption, .rightOption:
            return true
        default:
            return false
        }
    }
}

class ModifierKeyMonitor {
    static let shared = ModifierKeyMonitor()
    
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var selectedModifierKey: ModifierKey = .none
    private var isModifierPressed = false
    
    var onKeyDown: (() -> Void)?
    var onKeyUp: (() -> Void)?
    /// A regular key was pressed while the modifier is held: the press is a
    /// keyboard shortcut (⌘C), not a recording trigger.
    var onChord: (() -> Void)?
    private var chordReported = false
    
    init(modifierKey: ModifierKey = .none) { selectedModifierKey = modifierKey }
    
    @discardableResult
    func start(modifierKey: ModifierKey) -> Bool {
        guard modifierKey != .none else {
            stop()
            return false
        }
        
        stop()
        
        selectedModifierKey = modifierKey
        isModifierPressed = false
        
        let eventMask = CGEventMask(
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue)
        )
        
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: { (proxy, type, event, refcon) -> Unmanaged<CGEvent>? in
                guard let refcon = refcon else {
                    return Unmanaged.passUnretained(event)
                }
                
                let monitor = Unmanaged<ModifierKeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
                
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    monitor.reenableTap()
                    return Unmanaged.passUnretained(event)
                }
                
                if type == .keyDown {
                    monitor.handleKeyDown()
                } else {
                    monitor.handleFlagsChanged(event: event)
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            print("ModifierKeyMonitor: Failed to create event tap. Check accessibility permissions.")
            return false
        }
        
        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        
        if let source = runLoopSource {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            print("ModifierKeyMonitor: Started monitoring for \(modifierKey.displayName)")
        }
        return true
    }
    
    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
            }
        }
        eventTap = nil
        runLoopSource = nil
        isModifierPressed = false
        print("ModifierKeyMonitor: Stopped")
    }
    
    fileprivate func reenableTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
            print("ModifierKeyMonitor: Re-enabled tap after timeout")
        }
    }
    
    func handleFlagsChanged(event: CGEvent) {
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        
        guard keyCode == selectedModifierKey.keyCode else { return }
        
        let cgFlag = selectedModifierKey.physicalEventFlag
        let isPressed = flags.contains(cgFlag)
        
        if isPressed && !isModifierPressed {
            // Joining modifiers that are already held (⇧ then ⌘) completes a
            // shortcut; it is not a press of the trigger on its own.
            let others = flags.intersection([.maskCommand, .maskAlternate, .maskShift, .maskControl])
                .subtracting(selectedModifierKey.cgEventFlag)
            guard others.isEmpty else { return }
            isModifierPressed = true
            chordReported = false
            DispatchQueue.main.async {
                self.onKeyDown?()
            }
        } else if !isPressed && isModifierPressed {
            isModifierPressed = false
            DispatchQueue.main.async {
                self.onKeyUp?()
            }
        }
    }
    
    func handleKeyDown() {
        guard isModifierPressed, !chordReported else { return }
        chordReported = true
        DispatchQueue.main.async {
            self.onChord?()
        }
    }
    
    deinit {
        stop()
    }
}
